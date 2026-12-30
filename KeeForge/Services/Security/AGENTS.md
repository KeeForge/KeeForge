# Security Services

**Scope:** device-security integrations and secret-handling helpers outside the core models: Keychain, LocalAuthentication, the reveal/copy gate, passkey crypto, YubiKey challenge-response, screen privacy. Cross-service rules are in `../AGENTS.md`.

## Ownership

- `QuickUnlockKeychain`: how the app and both AutoFill extensions read, write, and replace the quick-unlock and express-unlock items. Neither side touches the express item through `KeychainService` directly.
- `BiometricService`: every LocalAuthentication prompt. It also owns `isBiometricAuthInProgress`, which `../AppSupport/MacLockMonitor` reads.
- `SecretAccessGate`: the device-owner gate and grace period in front of revealing or copying a protected value, one per database session (`DatabaseViewModel.secretAccess`). App targets only; AutoFill authenticates on its own and has no grace period.
- `SSHKeyEncoding` and `SSHKeyImport`: the OpenSSH key file format the Mac SSH agent reads (`../SSHAgent/AGENTS.md`), compiled on every platform, and the credential exchange's conversion of a PKCS #8 key into it. The conversion takes only keys the agent signs with, under the agent's own RSA check plus a verification against the public key, so an imported key either works there or is skipped.

## Invariants

### Keychain

- `com.keevault.sharedkeychain` must stay FIRST in the `keychain-access-groups` of all five entitlements files. `KeychainService` sets no `kSecAttrAccessGroup`, so its items land in the first listed group; reordering strands every stored quick-unlock key, because the app and extension stop seeing each other's items.
- Item naming is a compatibility boundary: service `com.keevault.app`, account `compositeKey:<database UUID>`, plus the legacy `compositeKey:<filename>` account that older installs still hold.
- The express-unlock item (`expressUnlockKey:<database UUID>`) holds one file version's KDF output and gets exactly the quick-unlock item's protection through the same `storeItem`. Storing or deleting the quick-unlock item by database ID deletes it first, so every key change drops it. A save writes it only beside a quick-unlock item holding the session's composite key, so it never opens a version that item could not. It is read only with the context that released the quick-unlock item, which `QuickUnlockKeychain.retrieve` then invalidates, and never prompts on its own; a failed read only costs the KDF. A hardware-key database never has one: it would open the vault without the YubiKey.
- The item is `WhenUnlockedThisDeviceOnly` with `quickUnlockAccessControlFlags`: `.biometryCurrentSet` on iPhone and iPad, `[.biometryCurrentSet, .or, .companion]` (Touch ID or an authorized Apple Watch) on the Mac. No flag admits the passcode or Mac login password. Keep it in step with `BiometricService.quickUnlockPolicy`.
- The `autoFillKeyFileAccess` item (Mac) holds what lets AutoFill read key files (`../Persistence/AGENTS.md`). It is `KeychainService`'s one item without an access-control flag, because a master-password unlock reads it without a prompt; it unlocks nothing by itself. Never put a key or key-file contents in it.
- For a database with `DatabaseReference.hardwareKey`, the stored item is the pre-key (`KDBXCrypto.preKey`), never the composite key, so quick unlock still needs the YubiKey and no response is persisted. `DatabaseListStore.setHardwareKey` deletes the item whenever a hardware key is added or removed, because its meaning changes.
- Quick unlock lasts `SettingsService.quickUnlockPasswordInterval` (App Group-shared, default `.never`) after the master key was last entered. A password unlock, rekey, or new database restarts the per-database date; a quick unlock only starts it for an item that has none. Availability checks treat a due item as absent, and `expireIfDue` deletes both items where an unlock would read them. `.always` is always due: `persist` stores nothing and deletes both items, and changing the setting expires every saved key that is now due (`expireDueKeys`).
- Every access to the master-entry date dictionary uses one process-wide leaf mutex in `QuickUnlockKeychain`. Hold it only for UserDefaults read/modify/write and phase observation: no Keychain, list/owner lock, await, MainActor callback or reentry while held. Callers may enter from list/owner into this leaf, never the reverse; expiration reads release it before deleting Keychain items. The shipped dictionary key/format and missing-date behavior stay unchanged. It fixes intraprocess lost updates only, not cross-process UserDefaults transactions or atomic Keychain/date pairing.
- Local app unlock and AutoFill publish only Keychain items under list-lock then owner flock, using the read-bound target/SHA and pre-read reference epoch. The keychain-only body reaches Keychain, LocalAuthentication availability and shared-default getters only; it must never reenter the database list or owner. The app/cloud wrapper around it keeps the policy and interval behavior. Legacy reference cleanup runs afterwards, outside the owner and off MainActor, by expected filename/reference CAS, and cannot undo already-written keys.
- Local rekey completion runs the same kind of nonisolated keychain-only body on a worker, with no MainActor callback or list reentry under the owner flock, and keeps the presence, store-failure, interval and legacy-item behavior. Its immediate try-list exception follows combined target/registry coordination after provider reads, never waits on list contention, and keeps the owner through any claimed Keychain effect; timeout or cancellation cannot undo it.

### Authentication

- Every reveal or copy of a protected value asks its session's `SecretAccessGate`, never `BiometricService` directly. A prompt raised around the gate neither honors the grace period nor ends it on failure.
- The grant is in memory only, on `ContinuousClock`, and never outlives the shortest period selected since it was earned. A tighter setting shortens it for good and Always Ask revokes it; lengthening, including to Never Ask, needs a new authentication, so an unlocked app in someone else's hands cannot extend it. A Never Ask grant has no time limit, so only an invalidation ends it.
- Whoever writes `SettingsService.authenticationGracePeriod` calls `SecretAccessGate.gracePeriodSettingDidChange()` afterwards, so every live gate caps its grant at the new value. The setter also counts its writes, and each gate tightens when asked: one write it did not hear about caps the grant at the current value, and more than one revokes it, since a value in between may have been Always Ask. Only writes through the setter are counted; a bare `UserDefaults` write that skips the call is not covered.
- An invalidation that lands while a prompt is up makes `authenticate(reason:)` throw `CancellationError`: the late answer grants neither the disclosure nor a grace period. When the session invalidates is in `../../ViewModels/AGENTS.md`.
- Reveal/copy gating uses `canAuthenticateDeviceOwner`, not `isAvailable`: a device without biometrics still prompts for the passcode or login password instead of skipping authentication.
- `isBiometricAuthInProgress` is read-only and stays true until every request token has ended; ending a token again has no effect. Requests begin before the system prompt appears and some callers wrap their own work. It does not mean a prompt is on screen; consumers must not treat it as one.

### Hardware key and passkeys

- `HardwareKeyService` answers through Yubico's `yubikit-swift`: over NFC in the iOS app and over USB in the Mac app and Mac AutoFill. The iOS AutoFill extension neither compiles it nor links YubiKit. A configuration whose transport the process lacks throws `unavailable` before any I/O.
- The Mac asks over the key's OTP (keyboard) HID interface, because YubiKeys don't answer HMAC-SHA1 over the USB smart card interface. macOS therefore wants Input Monitoring, and the app, direct-build and Mac AutoFill entitlements need `com.apple.security.device.usb`. YubiKit reports a denied open as a plain `setupFailed`, so `MacYubiKeyConnection` checks the permission itself, asks once, and throws `permissionDenied`; no key is `notConnected`. Never use `HIDOTPConnection()`: it waits for a key without end.
- A second request while one runs fails instead of queueing, on both platforms. `slotStatuses()` only reads the key's status report, so the key does not flash, and it cannot tell challenge-response from another slot configuration.
- A cancelled request never returns a response. On Mac the exchange runs in its own task and is cancelled through the status stream's `cancel`: cancelling the reading task would close the connection before the key is told to stop waiting for a touch. On iOS cancellation closes the NFC sheet. Both re-check cancellation after resuming.
- Over NFC a slot that needs a touch refuses the challenge; there is no touch wait. That comes from the key, not from YubiKit.
- NFC needs the `com.apple.developer.nfc.readersession.formats` entitlement (`KeeForge.entitlements`) plus `NFCReaderUsageDescription` and the YubiKey OTP and management AIDs in `../../Info.plist`. YubiKit selects the management application first, to read the firmware version.
- `PasskeyCrypto.aaguid` (`FF55D8C0-F4FB-4016-9FDD-56DBBD251802`) identifies KeeForge to relying parties and never changes. Registration is ES256 only, with "none" attestation.

### Screen privacy

- The iOS shield is up while the scene is in the background or the screen is recorded, mirrored, or AirPlayed. Turning off Settings → Security → Hide During Screen Recording and Sharing (`SettingsService.blockScreenCapture`, on by default, the same key as the Mac setting) makes a capture count as none; the background and app switcher shield never depends on it. An inactive scene (Face ID, Control Center, a system alert) keeps whatever it has: it neither shows the cover nor takes it down.
- iOS reports a running capture as over while a system overlay covers the app. Never trust `isScreenCaptured == false` at once after a capture was seen: the shield comes down only after `captureEndDelay` uncaptured while active.
- The app switcher snapshot leaves out a window that first appears once the scene is in the background. So deactivation puts the shield window on screen transparent, and entering the background only makes it opaque; do not wait for the background to show or create it, and never fade it in. Only a simulator or device check of the saved snapshot proves this (`Library/SplashBoard/Snapshots` in the app container); unit tests cannot background a scene.
- The shown shield takes touches, so nothing can be tapped blind behind it. During a capture it also ends editing in the app's windows: the keyboard sits above every app window and would show what is typed.
- The iOS cover matches `LaunchScreen.storyboard`; change them together.
- macOS capture blocking goes through one choke point (`ScreenProtectionService.windowSharingType(blockCapture:)`). A window the key-window sweep cannot reach, such as the quick-search panel, must apply that value itself.
- The Mac blur cover on resign-active is unconditional and covers every titled window, Settings included. Never add views to a window's frame view (AppKit warns about unknown subviews there). Capture blocking is best-effort; do not describe it as a guarantee.

## Tests

- `ExpressUnlockTests.swift` and `CredentialProviderCoordinatorTests` cover what the app and AutoFill read and store in the Keychain; `EntrySecretActionTests` covers the gate's callers.
- YubiKey coverage is layered so that only the radio and the USB device itself need a physical key. Each layer has its own seam; add a case at the lowest layer that can see the bug:
  - Key math: `ChallengeResponseKeyTests` pins KeePassXC's KDBX 4 and 3.1 derivations against pykeepass-built fixtures and an independent re-keying of `legacy-kdbx31` (`KDBX31ChallengeResponseFixture`).
  - Writes KeePassXC must open: the KDBX compatibility gate (`KDBXCompatibilityTests` `rekey-add-yubikey`, `rekey-yubikey-alone`, checked by `keepassxc-cli` on the Studio). KeePassXC treats `SHA256(response)` like a raw 32-byte key file, so the gate opens YubiKey files with that hash as the key file and needs no hardware.
  - Salt pinning and the session flows (unlock, save, Sync Now, rekey, creation, lock and cancellation): `HardwareKeyUnlockTests` through `DatabaseViewModel` with `YubiKeyEmulator`; AutoFill in `CredentialProviderCoordinatorTests`.
  - `MacYubiKeyConnection`'s answers, errors, one-at-a-time rule and cancellation: `MacYubiKeyConnectionTests`, through YubiKit's own protocol code, against `EmulatedOTPKey`, which checks every report as the firmware does.
  - The screens: `HardwareKeyUITests` (iOS, run on every `rc/*` tag) drives the real unlock page with the app's DEBUG-only emulated key (`-ui-testing` plus `UI_TEST_YUBIKEY_SECRET`, compiled out of release builds).
  - By hand, once per release that touches this area: `docs/checklists/2026-11-22-yubikey-hardware-checklist.md`, limited to what no seam reaches (Core NFC, IOKit and Input Monitoring, a real touch).
- `SSHKeyImportTests` covers `SSHKeyImport` and the shared armor; on the Mac it also parses and signs with every converted key through `SSHAgentKey`.
- The Mac screen-privacy policy functions and cover window configuration are unit-tested in `SettingsServiceTests`; how the cover looks is checked by hand (`../../../KeeForgeMac/SECURITY.md`).

## See also

- `../AGENTS.md`, `../Cloud/AGENTS.md`, `../AppSupport/AGENTS.md`
- `../../ViewModels/AGENTS.md`: lock, unlock, and `secretAccess` lifetime
- `../../../AutoFillExtension/AGENTS.md`: the extension's own unlock rules
- `../../../KeeForgeMac/SECURITY.md`, `../../../docs/threat-model.md`
