# App Support Services

**Scope:** app-scoped helpers behind UI behavior and secondary surfaces: settings storage, clipboard, favicons, feedback, attachment previews, review and What's New prompts, and the Mac lock, window-close, and menu bar quick access services. Cross-service rules are in `../AGENTS.md`.

## Ownership

- `SettingsService`: where each preference is stored (app-local or App Group-shared). `AppSettingsViewModel` owns their live effects.
- `MacWindowRestorationStore`: data-only Mac window topology and restoration decisions; `MacWindowCoordinator` is its only writer and the only owner of top-level frames (no AppKit frame autosave or state restoration). Inject the app's own defaults, never the App Group suite; records contain only database UUIDs, frames, launcher visibility, and frontmost UUID. Database and Databases windows have separate minimum sizes. Termination freezes recording until cancelled. Split geometry remains AppKit-owned under per-database autosave names and is removed with the database.
- `MacLockMonitor`: the macOS lock lifecycle. macOS has no "entered background" moment, so its triggers are what locks the vault there.
- `MacDatabaseWindowRegistry`: app-owned window-identity to database-ID mapping, resolving sheets/children to their database parent. Sessions never retain AppKit objects; unregistering clears callbacks.
- `MacWindowCloseGuard`: settles each registered database window's unsaved work independently and locks/cancels only its session on committed close. Cancel and save failure retain both.
- `MacQuickAccessController`: the opt-in status item, the quick-search panel, and the global shortcut, which exists only while the status item does. The app supplies its targets: `focusedDatabaseID`, `sessionForDatabase`, `showDatabaseWindow`, `showDatabaseList`, and `reopenApp` (the Dock reopen path). A plain click on the status item toggles the panel; a right-click or Control-click shows `MacStatusItemMenu` (Open KeeForge, Quit KeeForge), whose Quit goes through `NSApp.terminate` so the unsaved-work prompts and clipboard clear still run. No service looks up a database through `NSApp`'s key, main, or first window.
- `WhatsNewPresentationService`: the curated feature catalog. Add one case before each feature-bearing release, written from `CHANGELOG.md` as user-facing copy.

- The local socket transport owns same-user Unix sockets: mode 0600, bounded length-prefixed framing with caller-selected byte order and directional limits, stale-socket replacement, refusal of live sockets or non-socket files, and device/inode-checked removal. At most 64 connections by default each have a reader thread; new peers evict the connection longest without a complete request unless the consumer selects refusal at capacity. A consumer may stop accepting while retaining existing handles to send protocol shutdown frames; final stop closes them. Per-connection handlers receive frames and exactly one close callback serially; retained handles serialize immediate or delayed sends across threads, and close interrupts blocked I/O. A consumer may set a send timeout (a send that times out closes the connection) and then abandon blocked sends on a handle, which closes it if a send is or later becomes stuck on a peer that is not reading; without a timeout sends block as before. Protocol parsing belongs to each consumer.

## Invariants

### Target membership

- `MacLockMonitor`, `MacWindowCloseGuard`, `MacQuickAccessController`, `MacGlobalHotKey`, and the local socket transport are excluded from the iOS app in both project specs (the direct spec inherits the default exclusions), and the transport stays off both AutoFill allow-lists. Other Mac-only files compile everywhere behind `#if os(macOS)`.
- `SoftwareUpdateService` (Sparkle) compiles only with `KEEFORGE_DIRECT_DOWNLOAD`, and `StoreKitManager` only without it. `SoftwareUpdateServiceTests` therefore builds only with `project-direct.yml`.
- `SettingsService`, `FaviconService`, and `ClipboardService` are on the AutoFill allow-lists and must stay extension-safe on both platforms. That is why `SettingsService.MacHotKey` is an AppKit-free value type.

### Settings storage

- A setting the extension reads lives in the App Group suite: `clipboardTimeout`, `autoFillCopyTOTP`, `autoUnlockWithFaceID`, `quickAutoFillEnabled`, `quickUnlockPasswordInterval`, `passwordGeneratorOptions`, and the extension-written `successfulAutoFillCount`. `showWebsiteIcons` is shared too, but no extension code reads it today. Everything else stays in `UserDefaults.standard`. Moving one changes what shipped installs read.
- `clipboardTimeout` is shared so the app and extension agree on expiry; its getter migrates the older app-local value on first read.
- `AuthenticationGracePeriod` defaults to Never Ask on the Mac and Always Ask on iPhone and iPad, only while no value is stored; an unreadable stored value reads as Always Ask. Never Ask is its only unbounded case: the grant lasts until the session invalidates it. `../Security/SecretAccessGate` reads it.
- The SSH agent's settings (`macSSHAgentEnabled(in:)`, `macSSHAgentSelectedEntryIDs(in:)`, and their setters) take the `UserDefaults` to use instead of reading `.standard`. `../SSHAgent/MacSSHAgentController` passes the app's own and its tests a suite of their own, so a Mac test run never changes a developer's agent.
- The browser bridge's switch and its paired-browser records take the `UserDefaults` to use in the same way. `../BrowserBridge/BrowserPairingStore` owns the record format; none of it goes in the App Group defaults.

### Clipboard

- iOS: every copy carries a `UIPasteboard` expiration date and `.localOnly`, so the system expires it and it stays off Universal Clipboard. macOS has neither: a copy is marked `org.nspasteboard.ConcealedType` and cleared by an in-process timer.
- A clear timeout of Never sets no expiration date on iOS and no timer on macOS; only a lock or a later copy removes the value. On iOS a background lock does not scrub, so such a copy can stay on the pasteboard indefinitely. That is the user's explicit choice; the default stays 30 seconds.
- Both branches clear only while `changeCount` still matches the app's own write, so a later copy by the user is never clobbered.
- `clearOwnedContents()` runs on every lock, and on Mac when a quit goes ahead (`MacWindowCoordinator`), since the clear timer dies with the process. The single exception is iOS backgrounding (`../../ViewModels/AGENTS.md`), where the expiration date bounds the copy instead. macOS has no such bound, so a missed scrub there leaves the secret on the pasteboard.
- The AutoFill extension calls only the iOS branch (verification-code copy). The macOS timer would die with the extension process, so the coordinator gates the feature on `#if os(iOS)`; the Mac extension compiles the AppKit branch without calling it.

### Favicons

- Fetching is opt-in (`showWebsiteIcons`, default off) and goes only to `icons.duckduckgo.com`.
- The disk cache is a plaintext per-domain fingerprint of the vault. iOS keeps it in the App Group container; macOS keeps it in the app's own Application Support so the fingerprint stays out of shared storage. No extension code reads the cache today; keep the path code Foundation-only because the file is still compiled into both extensions.
- An icon being stored inside the database is fetched with `cachingToDisk: false` (`FaviconIconEncoder.downloadedIconData(for:)`): it is already kept encrypted, and a second plaintext copy would widen the fingerprint for nothing.
- The host serves each site's own favicon (often a 16/32/48/64 px `.ico`, sometimes a single 32 px PNG) and takes no size parameter. `FaviconService.image(from:)` decodes the largest frame, for display and for the icon stored in the database. Views that draw a bitmap too small to fill a large slot sharply put it on a neutral tile instead (`IconBitmapLayout`).
- Fetches use a dedicated ephemeral session, never `URLSession.shared`: its persisted Alt-Svc cache can leave CFNetwork hanging in a QUIC handshake on networks that drop UDP 443. See `sessionConfiguration()`.

### Feedback and temporary files

- `FeedbackSubmissionService` sends only on explicit submit, only to `feedback.keeforge.com`: the message, optional contact email with consent, an optional photo up to 5 MiB, and the error context of the failure being reported (category, code, details).
- That context comes from `DatabaseOpenFailure` and carries no file names, paths, or vault data. Do not attach anything else automatically.
- `AttachmentPreviewFileStore` files are plaintext attachment contents tracked by the owning database session's preview owner ID. Consumers pass that owner to `write` and `remove`; lock and reload clear only that owner's files. App-global `purgeOrphanedFiles()` at launch cleans up after a crash and is a no-op while any owner has tracked previews; `removeAll()` is for a Mac quit that goes ahead and removes every preview.

### Mac lock, window close, quick access

- `AutoLockTimeout` has no Immediately case on Mac (it is `#if os(iOS)`), and the Mac default is 5 Minutes, so every Mac session has a real inactivity timer unless the user picks Never. A stored Immediately fails to decode on Mac and reads as that default; nothing rewrites it.
- Screen lock, screensaver, sleep, and session resign request locks immediately for every session and cancel any background deadline. App deactivation locks only under the strict `MacLockPolicy`, after `macBackgroundLockDelay` (app-local, default Immediately). Activation within the delay, delay edits, stop, and the last open session locking cancel that deadline; activation once the wall-clock delay has passed locks instead; one session locking must not remove the protection of others. Authentication holds retain their independent immediate settlement.
- Under the strict policy, a deactivation caused by the app's own authentication prompt is held, not excused: it needs both a pending request (`BiometricService.isBiometricAuthInProgress`) and the system authentication UI in front (`ForegroundApplication.isSystemAuthenticationPrompt`). Any other application coming forward locks.
- When the last pending request ends the hold settles: KeeForge is active again within `defaultReactivationGracePeriod`, or it locks.
- The close guard proxies only registered database windows and preserves their delegates. Prompt grants and answers must match the original registration and session; repeated closes cannot stack prompts.
- User events reset only their registered database session, throttled per database; sheet/child activity belongs to the parent. Settings and panels reset nothing. Activation evaluates existing deadlines without renewing them; system authentication holds remain app-wide.
- The quick-search panel is a non-activating `NSPanel` with `canBecomeMain == false`: it is not a registered database host and extends no inactivity deadline. It holds no entry data and no session, only the focused database's ID. It searches that one database and shows its locked or no-database state rather than falling back to another open database; results and actions carry their database ID.
- Every panel close goes through `MacQuickSearchViewModel.panelDidHide()`, which decides whether the search is kept for the next opening. Do not clear or keep the query anywhere else.
- The panel is outside `ScreenProtectionService`'s key-window sweep, so it sets its own `sharingType` from Block Screen Capture.
- Only the password copy activates KeeForge (LocalAuthentication needs the active app); the previous app is re-activated when the prompt ends, however it ends.
- The panel's key monitor leaves every key to the field while an input method is composing (`isComposingText(in:)`), because those keys confirm and cancel candidates.
- The global shortcut uses Carbon `RegisterEventHotKey`, the only public API that works sandboxed without the Accessibility permission. Registration fails rather than taking a combination another app holds.

### Prompts and notices

- `MacTransitionNoticeService` shows its sheet when the App Group list exists or the container cannot be resolved at all. A nil container means macOS denied the group to this build (another build shares the bundle id), which is exactly when the list is empty and the user needs the instructions.
- `MacAppSuggestionService` suggests the native app only when `ProcessInfo.isiOSAppOnMac` is true.
- `WhatsNewPresentationService` presents nothing while Show What's New After Updates is off and leaves that version unclaimed. The UI-testing override still decides first.
- `ReviewPromptService` no-ops outside App Store builds; macOS has no scene entry point, so `AppDelegate` installs `requestReviewHandler` once; it asks for review in the current command-target database window's content controller.
- `ReviewPromptService` asks at most once per `CFBundleShortVersionString`, only after a clean save or, once the AutoFill extensions have counted enough fills in `SettingsService.successfulAutoFillCount`, a clean unlock (the extension cannot present the prompt). A success that follows an error the user just saw never prompts and does not use up the version.
- `AutoFillStatusService.requestEnableAutoFill` returns false when the prompt closed with the provider still off; callers must report that so the tap does not look like a switch that reset itself.

## Tests

- `SettingsServiceTests`, `FaviconServiceTests`, `FaviconIconEncoderTests`, `FeedbackSubmissionServiceTests`, `AttachmentPreviewFileStoreTests`, `ReviewPromptServiceTests`, `WhatsNewPresentationServiceTests` (`AutoFillStatusService` is covered through `DatabaseListViewModelTests`).
- Mac restoration: `MacWindowRestorationStoreTests` covers persistence, allowed JSON fields, supported-reference filtering, frame constraints with separate minimum sizes, launcher/Quick Launch/explicit-open precedence, termination snapshots, and split geometry cleanup. Wiring into real window lifetime is in `MacWindowCoordinatorTests`.
- Local sockets: `LocalSocketServerTests` uses real sockets for lifecycle, framing, asynchronous sends, send timeouts, close callbacks, and eviction (`KeeForgeMacTests` only).
- Mac: `MacDatabaseWindowRegistryTests`, `MacLockMonitorTests`, `MacWindowCloseGuardTests`, `MacQuickAccessControllerTests`, `MacQuickSearchViewModelTests`, `MacTransitionNoticeServiceTests` (all `KeeForgeMacTests` only).
- `ClipboardService` has no class of its own; scrubbing on lock is covered in `AutoLockTests`.
- UI tests suppress the AutoFill tip unless `UI_TEST_SHOW_AUTOFILL_TIP=1` and force the Mac app banner with `UI_TEST_SHOW_MAC_APP_SUGGESTION=1`.

## See also

- `../AGENTS.md`, `../Security/AGENTS.md`
- `../../ViewModels/AGENTS.md`: lock and clipboard rules, `MacQuickSearchViewModel`
- `../../../KeeForgeMac/README.md`, `../../../KeeForgeMac/SECURITY.md`
