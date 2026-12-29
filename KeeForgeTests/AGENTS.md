# KeeForgeTests

**Scope:** every unit test for the app, the AutoFill coordinator, and the KDBX core, compiled into both `KeeForgeTests` (iOS) and `KeeForgeMacTests` (macOS). Shared fakes and helpers are in `Support/` ([Support/AGENTS.md](Support/AGENTS.md)); bundled databases are described in [../TestFixtures/README.md](../TestFixtures/README.md).

## Picking a slice

Prefer a unit test here over a UI test unless the behavior only exists as UI. Run the class for the type you changed, on the platform you changed; the commands are in the root `AGENTS.md`.

- `-only-testing:` takes a class name, not a file name. Find the test class declaration rather than assuming it matches the filename.
- A change to shared source runs its class under both `KeeForgeTests/` and `KeeForgeMacTests/`. A suite wrapped in `#if os(macOS)` exists only under `KeeForgeMacTests/`.
- A change to format or save behavior also needs `KDBXCompatibilityTests`, and before a release the external gate in [../ci_scripts/AGENTS.md](../ci_scripts/AGENTS.md).

## Where a test belongs

Classes are named after the type they test; each folder's `AGENTS.md` lists the mappings that are not obvious. Beyond those:

- Tested in a package, not here: the KDBX container, KDFs, ciphers and key files (`../Packages/KDBXKit`), the XML document (`../Packages/KDBXXML`), TOTP, HOTP, Base32 and `otpauth` (`../Packages/OneTimeCodes`; `TOTPGeneratorTests` covers only the app adapter), the WebDAV and FTP clients (`../Packages/RemoteFileTransports`), and site matching (`../Packages/SiteMatching`).
- A cloud or AutoFill save flow that ends in a reopened database: `CloudSaveReopenTests`, never `KDBXCompatibilityTests` (see Compatibility matrix).
- Something else happening while a cloud database opens, saves or syncs (a list refresh, AutoFill use, a finished upload, another device's save): `CloudTimingTests`, which runs each case on every provider in `Support/CloudServiceStandIns.swift`. A new provider or a new kind of interruption joins there, so it is tried against all the others.
- The real Dropbox and OneDrive: `RealCloudServiceTests`, skipped unless `scripts/release-tour/real-services.sh` runs it. It uses somebody's own accounts, so every call goes through `ReleaseCheckFolder`; never give it the provider itself.
- `PendingLocalSaveTests` covers the Mac AutoFill write-back, conflict, merge, retained backup and rekey paths. Run it with the saver, credential registration, and compatibility suites when that flow changes.
- `SaveStateMachineTests` pins the state and admission tables of `../docs/save-state-machine.md`, with fixed records from shipped versions. A changed expectation there is a behavior change; run it with either saver suite.
- `MacSidebarSnapshotTests`, `MacSidebarGroupActionsTests` and `MacDatabaseStatusTests` are all in `MacSidebarModelTests.swift`.
- `BrowserHostRelayTests` compiles the native-messaging host's relay logic directly into the Mac test bundle.
- Not unit-testable here: the live `FTPNetworkStream` (needs a server), live StoreKit purchases, and typed key events in an inactive Mac app (covered in `KeeForgeMacUITests`).

## Invariants

### Two targets, one folder

- `KeeForgeMacTests` compiles this folder, so every test costs both platforms. Keep tests platform-neutral; wrap a macOS-only suite or case in `#if os(macOS)` (and an iOS-only one in `#if os(iOS)`).
- `DropboxCloudProviderTests.swift` and `OneDriveCloudProviderTests.swift` are excluded from `KeeForgeMacTests` in `project.yml`: they import SwiftyDropbox and MSAL, which the Mac app does not link. Add any new suite that imports a cloud SDK to that list. The Mac side is carried by `CloudProviderRegistryTests` and `URLSchemeFormatTests`.
- `AutoFillStoreInspectorGroupingTests` compiles only under `DEBUG`, `SoftwareUpdateServiceTests` only under `KEEFORGE_DIRECT_DOWNLOAD` (the direct-download Mac build).
- A new bundled fixture is added to the `UnitTestFixtures` template in `project.yml`, which both targets use.
- Bundled fixtures are read-only inputs. A test that saves copies the fixture to a temporary directory first. `Support/BundledFixtureGuard.swift`, the bundles' principal class, fails any test that changes a bundled `.kdbx`, `.key`, or `.keyx` and restores it, because Xcode Cloud randomizes the order and a modified fixture breaks whichever test reads it next. The Studio's signed Mac bundle is read-only, so a Mac run there cannot show such a write; iOS and unsigned CI runs can.

### Isolation from real user data

- Both targets are hosted by the real app. `AppGroupContainer.isRedirectedForTesting` sends App Group storage to a temporary container; without it a Mac run's `DatabaseListStore.clearAll()` deletes the developer's own database list and backups. `AppGroupIsolationTests` is the gate; never bypass the redirect. The redirected container is reached through a symlink, as a device's `/private/var` container resolves to another spelling; compare paths under it with `resolvingSymlinks`, not `.path` or `resolvingSymlinksInPath()`. A test of the `/private` spelling sets `AppGroupContainer.containerOverrideForTesting` to a `/private`-spelled container and calls `DatabaseListStore.clearAll()` before and after; the sandboxed Mac host builds it under its `/var/folders` directories.
- The host app does not answer the pending-upload Darwin notification under unit tests (`KeeForgeApp`, `AppDelegate`): its drain and list reload would take the journal and list locks a test is timing. A test that needs a drain runs its own `PendingUploadDrainer`.
- Tests that scan Documents set `DatabaseListStore.documentsDirectoryOverride`; never touch the real directory. `FaviconServiceTests` redirects `FaviconService.cacheContainerURLOverride` to a temporary directory before reading or clearing the disk cache so macOS runs never clear the developer's Application Support favicon cache.
- `MacSSHAgentControllerTests` gives the controller a `UserDefaults` suite and a `NotificationCenter` of its own and a socket in a temporary directory. Never point it at `UserDefaults.standard`, which in the hosted Mac app holds the developer's real agent settings. Its OpenSSH round trip (`ssh-add`, `ssh-keygen`) skips in a sandboxed test host.
- `MacBrowserBridgeControllerTests` gives the controller and its pairing store a `UserDefaults` suite, the shared fake bridge Keychain, a socket in a short temporary directory, an injected pairing clock and an injected device-owner gate. Never point it at `UserDefaults.standard` or the real Keychain.
- `LocalDatabaseSaverTests` saves attachments at the reader's size limit and holds several hundred megabytes. Do not add tests of that size elsewhere.
- AppKit controller tests construct hosts without ordering windows; native layout, keyboard/focus, and screenshots belong in the Mac UI suite. Database windows built in tests pass `persistsLayout: false`, so no split geometry reaches the host app's defaults (frames are never autosaved), and the coordinator gets a recording presenter and its own `NotificationCenter`. A coordinator under test gets a `MacWindowRestorationStore` on an isolated suite or none, never `.standard`; the host app itself never restores or records while it hosts unit tests (`AppGroupContainer.isRedirectedForTesting`), and tests never call `NSApp.terminate`: they drive `requestTermination(reply:)` with an injected prompt.
- Inject the prompt, clipboard, clock, notification centers, and window effects. No unit test raises a system authentication prompt, writes the real pasteboard, shows a window, registers a global hot key, or locks the screen.
- Keychain-dependent cases (`CloudTokenStore`, `KeychainService`, WebDAV and FTP credentials) `XCTSkip` when the host cannot write the Keychain. A skip is not coverage.
- `ViewRenderTests` (iOS only) writes PNGs for visual review and skips unless `VIEW_RENDER_DIR` is set; `scripts/render-views.sh` sets it and runs each shipped language. It asserts nothing about layout. Small views go through `ImageRenderer`; whole screens with Form, Toggle, Slider, Picker, or a navigation bar go through `renderScreens`, which snapshots a window in the test host, because `ImageRenderer` draws UIKit-backed controls as placeholders. Secure fields render blank either way.
- Suites that touch the AutoFill identity store follow the reset rule in [Support/AGENTS.md](Support/AGENTS.md).

### KDBX layering

- Each layer has one home: the XML document in the KDBXXML package tests, the model's mapping onto it in `KDBXRoundTripTests`, encrypted container in the KDBXKit package tests, model saves in `KDBXWriterTests`, in-memory edits in `DatabaseDraftTests`, save-path safety (conflict, backup, verification, rekey, re-encryption) in the two saver suites and `CredentialProviderSaveTests` with representative edits only.
- The all-edit matrix lives only in `KDBXCompatibilityTests` and `Support/KDBXCompatibilitySupport.swift`. Do not copy it into writer, draft, or saver tests.
- Merge semantics belong to the two merger suites. The merge write path is the single compatibility scenario `merge-remote-divergence`.
- `KDBXMergerOracleTests` enumerates `../TestFixtures/Merge/manifest.json`. A scenario flagged `oracleMatchesSpec: false` must declare a `SpecOutcome` in the test, because `keepassxc-cli` does not apply `DeletedObjects`, adopt `Meta/RecycleBinUUID`, or update a moved entry's `LocationChanged`.
- `PendingUploadQueueTests` is the decode-compatibility gate for the pending-upload marker: marker JSON written by a shipped version must keep decoding.

### Compatibility matrix

- `KDBXCompatibilityTests` is the KeePassXC format gate: the release runs the whole class. It holds only tests about the KDBX bytes KeeForge writes, through the writer, draft, editor and local saver, written and reparsed (and, for matrix scenarios, handed to KeePassXC). A test about cloud saving, the upload journal, sync state, providers or AutoFill upload queueing goes in its own suite (`CloudSaveReopenTests`, the saver and cloud suites) even when it ends by reopening the database. `../ci_scripts/validate_architecture.py` fails generation when this file names cloud-upload machinery.
- Every descriptor in `KDBXCompatibilitySupport.artifactDescriptors` is executed by exactly one `KDBXCompatibilityTests` method, which emits the bytes it just wrote for `../ci_scripts/run_kdbx_compatibility_gate.sh`. Nothing is re-run to produce a file; the Argon2 work would double.
- An emitting method creates an `ArtifactCollector`, runs scenarios through `collector.run(_:on:)` rather than `scenario.apply(to:)`, and ends with `try collector.emit()`. The collector throws on an undeclared or repeated artifact and on an empty emit. The password-only rekey artifact goes through `runLocalRekey` (the production local saver) and is the installed ciphertext; collecting it must not encrypt the scenario again.
- Each manifest fragment repeats the full expected artifact list, so a method that stops contributing fails the gate instead of shrinking coverage.
- To add a scenario: declare it in `artifactDescriptors`, run it in one method, and list its external expectations or add it to the matching `scenarioIDsWithout…Expectations` set. Lookups throw on an unlisted id and `test_externalExpectationTables_areExhaustiveOverEveryArtifactScenario` fails on stale ones.
- `smokeFixtures` feeds both the representative-fixture sweep and `artifactDescriptors`. A fixture with a dedicated deeper test goes in `smokeFixtureIDsWithDedicatedTests` so the sweep skips it; `kitchen-sink` is outside `smokeFixtures` and owned by its own method.
- `Scenario.apply` compares `binaryPoolDigest` (the whole inner-header pool, referenced or not) on every scenario, in addition to per-attachment hashes. Keep both: only the digest sees a dropped orphan, a reordered pool, or a flipped protection flag.
- `keepassxc-cli` cannot show group tags, opaque XML, `PublicCustomData`, or unknown inner-header fields. The gate proves those files still open with secrets and attachments intact; byte-faithful preservation is asserted in-process and must stay there.

### Localization and bundle tests

- `LocalizationTests` reads the four raw `.xcstrings` catalogs from the test bundle, never the source checkout: Xcode Cloud test machines have no checkout.
- A `postCompileScripts` phase on both test targets in `project.yml` copies them under disambiguated names. It is a script, not resource membership, because a compiled catalog drops the per-key `state` the test inspects.
- Renaming or moving a catalog means updating both copy scripts and `catalogSources` in the test. A new locale joins `shippedTranslationLocales`.
- `URLSchemeFormatTests` reads `Bundle.main`, the host app, so it sees substituted build settings. It is the only check before App Store Connect that a placeholder did not produce an illegal URL scheme.

### Durability, journal and concurrency tests

These protect the local save, rekey, pending-save and cloud-upload paths, where a mock that grants its own success hides data loss.

- Local durability spans `LocalDatabaseSaverTests`, `PendingLocalSaveTests`, `DatabaseViewModelTests`, `MasterKeyChangeViewModelTests`, `EncryptionSettingsViewModelTests`, and the credential save, registration and picker-creation suites. Key-file preference publication is in `DatabaseListViewModelTests`, pending cloud merges in `DatabaseViewModelCloudSyncTests`, and Cloud Recovery without a registered database in `MacDatabasesSheetsTests`.
- `CloudFileCreationCoordinatorTests.testOptInTwoProcessRestart` skips unless its `KEEPFORGE_CREATION_RESTART_*` variables are set; its directory must lie outside the redirected App Group.
- Faults cross the real filesystem, registry and storage boundaries through the production saver, owner and journal. A mocked throw alone does not prove a staging failure. Mocks and provider stubs supply only external IO and record effects; they never supply an authority result, a settled journal, a successful save, a marker deletion, or a saved hash that grants key-publication authority. Drive OneDrive through an isolated `URLSession` with a `URLProtocol`, and WebDAV and FTP through their real clients. Inject a cloud metadata write fault at the durable IO boundary, after the registry decode and CAS.
- Assert the effects separately: encryptions, replacements, uploads or requests sent, exact target, cache and pending-payload bytes, and who owns them. A lost acknowledgement must not resend. Preserve the OneDrive create retries shipped versions perform.
- Every suspended worker has a bounded entry and release, and the test joins the whole production task before cleaning up the shared store. A missing join is a test failure, never permission to reset the store under a running worker.
- Publication that is paused, timed out or cancelled must not block the MainActor (assert a heartbeat) or a direct secret lock, which never joins the IO. A contended list lock rejects immediately instead of waiting.
- Recorders behind a `Sendable` production seam must be thread-safe.
- Master-entry date concurrency belongs to `QuickUnlockPasswordIntervalTests`: a real local rekey against the production cloud quick-unlock persistence. That Keychain-backed case may skip on host policy; the storage-only concurrent removal, clear and read cases never do. Phase hooks observe ordering only. They never re-enter the list or owner locks or the Keychain while the master-entry date mutex (`QuickUnlockKeychain`) is held.
- Local read-key tests inject the dedicated keychain-only seam; cloud tests keep the cloud seam.
- A positive local session fixture registers its reference before any IO; an unregistered reference is a separate negative control. An express-unlock fixture registers real temporary ciphertext and uses the production reader. A created-session fixture goes through actual creation. A planned-write fixture keeps an eligible current-epoch source, so its own provisional ownership does not block it.
- Compare pending paths by canonical target, file and parent identity, and check source order and bytes. Partial retirement follows admitted receipt order, not source UUID order, which is random.
- Keep these as distinct cases, because one passing does not imply the other: a rekey receipt superseded by a same-epoch in-place restore, and an active barrier with an unchanged receipt inode, so an identity-only fence cannot pass (in both, the old callback leaves the fresh composite and express items alone and adds no encryption or replacement); a merge's own notification after handoff, and an independent drainer holding the lease before it; a save that finishes after lock, and an old action invalidated by a new session; cancel-only and lock-only merge; a pending revocation, and an effect already claimed.
- A moved-file save test requires a durable post-commit bookmark, exact target and cache bytes, and a usable later save or rekey. A same-session rekey test forces a real durable read renewal and pauses only the old publication.
- Whole-tree expectations for a RAM draft export apply the effective KDBX serialization policy first (protected Password, representable timestamps). The generic compatibility snapshot stays exact.
- Where a host cannot enforce a permission or file-protection class, prove that with an independent filesystem control before skipping. Never replace the class-A assertion with an unconditional simulator skip.
- A typecheck, a static source check or a skipped Keychain case is not a runtime result. Report such tests as unrun.

## Designated gates

- `AutoFillExtension/CredentialProviderCoordinator.swift`: `CredentialProviderCoordinatorTests`, on both platforms. It pins `cleanup()` on every completion path. The Mac shell's window-close and alert paths are `CredentialProviderShellMacTests`.
- `DatabaseViewModel` is split by concern: `DatabaseViewModelTests`, `DatabaseViewModelCloudSyncTests`, `AutoLockTests`, `HardwareKeyUnlockTests`, `SecretAccessSessionTests`, `SortOrderTests`. The vault half of macOS window close is an `#if os(macOS)` section of `DatabaseViewModelTests`.
- Rekey and re-encryption: the write is in the saver suites, the session guards in `DatabaseViewModelTests`.
- Editor completion across a save conflict: `EntryEditCompletionGateTests` owns the gate's state transitions, `DatabaseEditorCoordinatorTests` the integrated merge and dismissal sequence. Editor save and reopen against the real saver is in `KDBXCompatibilityTests`.

## See also

- [Support/AGENTS.md](Support/AGENTS.md), [../TestFixtures/README.md](../TestFixtures/README.md)
- [../ci_scripts/AGENTS.md](../ci_scripts/AGENTS.md): the external KDBX compatibility gate
- [../AGENTS.md](../AGENTS.md): "macOS tests", where Mac behavior gets tested
- [../KeeForgeUITests/AGENTS.md](../KeeForgeUITests/AGENTS.md), [../KeeForgeMacUITests/AGENTS.md](../KeeForgeMacUITests/AGENTS.md)
