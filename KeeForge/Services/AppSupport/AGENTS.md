# App Support Services

**Scope:** app-scoped helpers behind UI behavior and secondary surfaces: settings storage, clipboard, favicons, feedback, attachment previews, review and What's New prompts, and the Mac lock, window-close, and menu bar quick access services. Cross-service rules are in `../AGENTS.md`.

## Ownership

- `SettingsService`: where each preference is stored (app-local or App Group-shared). `AppSettingsViewModel` owns their live effects.
- `MacWindowRestorationStore`: data-only Mac window topology and restoration decisions; `MacWindowCoordinator` is its only writer and the only owner of top-level frames (no AppKit frame autosave or state restoration). Inject the app's own defaults, never the App Group suite; records contain only database UUIDs, frames, launcher visibility, and frontmost UUID. Database and Databases windows have separate minimum sizes. Termination freezes recording until cancelled. Split geometry remains AppKit-owned under per-database autosave names and is removed with the database.
- `MacDatabaseWindowRegistry`: app-owned window-identity to database-ID mapping, resolving sheets/children to their database parent. Sessions never retain AppKit objects; unregistering clears callbacks.
- `MacQuickAccessController`: the opt-in status item, the quick-search panel, and the global shortcut, which exists only while the status item does. The app supplies its targets as closures; no service looks up a database through `NSApp`'s key, main, or first window. The status menu's Quit goes through `NSApp.terminate` so the unsaved-work prompts and clipboard clear still run.
- `WhatsNewPresentationService`: the curated feature catalog. Add one case before each feature-bearing release, written from `CHANGELOG.md` as user-facing copy.

## Invariants

### Target membership

- `MacLockMonitor`, `MacWindowCloseGuard`, `MacQuickAccessController`, `MacGlobalHotKey`, and `LocalSocketServer` are excluded from the iOS app in `../../../project.yml`, and `LocalSocketServer` stays off both AutoFill allow-lists. Other Mac-only files compile everywhere behind `#if os(macOS)`.
- `SoftwareUpdateService` (Sparkle) compiles only with `KEEFORGE_DIRECT_DOWNLOAD`, and `StoreKitManager` only without it. `SoftwareUpdateServiceTests` therefore builds only with `project-direct.yml`. `AppDelegate` creates `SoftwareUpdateService.shared` at launch, because the daily update check runs only once it exists.
- `SettingsService`, `FaviconService`, and `ClipboardService` are on the AutoFill allow-lists and must stay extension-safe on both platforms. That is why `SettingsService.MacHotKey` is an AppKit-free value type.

### Settings storage

- A setting the extension reads lives in the App Group suite: `clipboardTimeout`, `autoFillCopyTOTP`, `autoUnlockWithFaceID`, `quickAutoFillEnabled`, `quickUnlockPasswordInterval`, `passwordGeneratorOptions`, `showWebsiteIcons`, and the extension-written `successfulAutoFillCount`. Everything else stays in `UserDefaults.standard`. Moving one changes what shipped installs read.
- `AuthenticationGracePeriod` defaults to Never Ask on the Mac and Always Ask on iPhone and iPad, only while no value is stored; an unreadable stored value reads as Always Ask. Never Ask is its only unbounded case: the grant lasts until the session invalidates it. `../Security/SecretAccessGate` reads it.
- The SSH agent's settings, and the browser bridge's switch and paired-browser records, take the `UserDefaults` to use instead of reading `.standard`, so a Mac test run never changes a developer's agent or pairings. `../BrowserBridge/BrowserPairingStore` owns the record format; none of it goes in the App Group defaults.

### Clipboard

- iOS copies carry an expiration date and `.localOnly`. macOS has neither: a copy is marked `org.nspasteboard.ConcealedType` and cleared by an in-process timer.
- A clear timeout of Never sets no expiration date and no timer; only a lock or a later copy removes the value, and on iOS a background lock does not scrub it. That is the user's explicit choice; the default stays 30 seconds.
- Both branches clear only while `changeCount` still matches the app's own write, so a later copy by the user is never clobbered.
- `clearOwnedContents()` runs on every lock, and on Mac when a quit goes ahead (`MacWindowCoordinator`), since the clear timer dies with the process. The single exception is iOS backgrounding (`../../ViewModels/AGENTS.md`), where the expiration date bounds the copy instead. macOS has no such bound, so a missed scrub there leaves the secret on the pasteboard.
- The AutoFill extension calls only the iOS branch (verification-code copy). The macOS timer would die with the extension process, so the coordinator gates the feature on `#if os(iOS)`; the Mac extension compiles the AppKit branch without calling it.

### Favicons

- Fetching is opt-in (`showWebsiteIcons`, default off).
- The disk cache is a plaintext per-domain fingerprint of the vault. iOS keeps it in the App Group container, where the iOS AutoFill picker reads already-cached icons but never fetches; macOS keeps it in the app's own Application Support, out of shared storage. An icon stored inside the database is fetched with `cachingToDisk: false`. Keep the path code Foundation-only because the file is compiled into both extensions.
- The host serves each site's own favicon, often small and multi-frame, and takes no size parameter. Views that draw a bitmap too small to fill a large slot sharply put it on a neutral tile instead (`IconBitmapLayout`).
- Fetches use a dedicated ephemeral session, never `URLSession.shared`, whose persisted Alt-Svc cache can hang on networks that drop UDP 443 (`sessionConfiguration()`).

### Feedback and temporary files

- `FeedbackSubmissionService` sends only on explicit submit, only to `feedback.keeforge.com`: the message, optional contact email with consent, an optional photo up to 5 MiB, and the error context of the failure being reported (category, code, details).
- That context comes from `DatabaseOpenFailure` and carries no file names, paths, or vault data. Do not attach anything else automatically.
- `AttachmentPreviewFileStore` files are plaintext attachment contents tracked by the owning database session's preview owner ID. Consumers pass that owner to `write` and `remove`; lock and reload clear only that owner's files. `purgeOrphanedFiles()` runs at launch, and `removeAll()` is only for a Mac quit that goes ahead.

### Mac lock, window close, quick access

- Screen lock, screensaver, sleep, and session resign request locks immediately for every session and cancel any background deadline. App deactivation locks only under the strict `MacLockPolicy`, after `macBackgroundLockDelay` (app-local, default Immediately). Activation within the delay, delay edits, stop, and the last open session locking cancel that deadline; activation once the wall-clock delay has passed locks instead; one session locking must not remove the protection of others. Authentication holds retain their independent immediate settlement.
- Under the strict policy, a deactivation caused by the app's own authentication prompt is held, not excused: it needs both a pending request (`BiometricService.isBiometricAuthInProgress`) and the system authentication UI in front. Any other application coming forward locks, and so does KeeForge not being active again shortly after the prompt ends.
- The close guard proxies only registered database windows and preserves their delegates. Prompt grants and answers must match the original registration and session; repeated closes cannot stack prompts.
- User events reset only their registered database session, throttled per database; sheet/child activity belongs to the parent. Settings and panels reset nothing. Activation evaluates existing deadlines without renewing them; system authentication holds remain app-wide.
- The quick-search panel is a non-activating `NSPanel` with `canBecomeMain == false`: it is not a registered database host and extends no inactivity deadline. It holds no entry data and no session, only the focused database's ID. It searches that one database and shows its locked or no-database state rather than falling back to another open database; results and actions carry their database ID.
- Every panel close goes through `MacQuickSearchViewModel.panelDidHide()`, which decides whether the search is kept for the next opening. Do not clear or keep the query anywhere else.

### Local sockets (`LocalSocketServer`)

- Sockets are same-user, mode 0600, with bounded length-prefixed frames. Startup replaces a stale socket but refuses a live one or a non-socket file, and removal checks device and inode so it never deletes another agent's socket. Protocol parsing belongs to each consumer.
- Connections are capped, each with a reader thread. A new peer evicts the connection longest without a complete request unless the consumer selects refusal at capacity.
- Handlers receive frames and exactly one close callback, serially. Retained handles serialize immediate or delayed sends across threads, and close interrupts blocked I/O. A consumer may stop accepting while keeping existing handles to send shutdown frames; the final stop closes them.
- Without a send timeout, a send blocks as long as the peer does not read. With one, a timed-out send closes the connection, and the consumer may abandon blocked sends on a handle.

### Prompts and notices

- `WhatsNewPresentationService` presents nothing while Show What's New After Updates is off and leaves that version unclaimed. The UI-testing override still decides first.
- `ReviewPromptService` no-ops outside App Store builds; macOS has no scene entry point, so `AppDelegate` installs `requestReviewHandler` once; it asks for review in the current command-target database window's content controller.
- `ReviewPromptService` asks at most once per `CFBundleShortVersionString`, only after a clean save or, once the AutoFill extensions have counted enough fills in `SettingsService.successfulAutoFillCount`, a clean unlock (the extension cannot present the prompt). A success that follows an error the user just saw never prompts and does not use up the version.
- `AutoFillStatusService.requestEnableAutoFill` returns false when the prompt closed with the provider still off; callers must report that so the tap does not look like a switch that reset itself.

## Tests

- `AutoFillStatusService` is covered through `DatabaseListViewModelTests`; `ClipboardService` scrubbing on lock in `AutoLockTests`; window restoration wiring in `MacWindowCoordinatorTests`.
- `LocalSocketServerTests` and the `Mac*` suites run only in `KeeForgeMacTests`.
- UI tests suppress the AutoFill tip unless `UI_TEST_SHOW_AUTOFILL_TIP=1` and force the Mac app banner with `UI_TEST_SHOW_MAC_APP_SUGGESTION=1`.

## See also

- `../AGENTS.md`, `../Security/AGENTS.md`
- `../../ViewModels/AGENTS.md`: lock and clipboard rules, `MacQuickSearchViewModel`
- `../../../KeeForgeMac/README.md`, `../../../KeeForgeMac/SECURITY.md`
