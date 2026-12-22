# KeeForgeMac

**Scope:** the native macOS app's AppKit shell in `App/`: startup, windows, menus, Settings, the split workspace and toolbar, and sheet and alert presenters with the SwiftUI forms they host. `README.md` describes how each window, the toolbar and the workspace are put together, plus distribution channels, entitlements and `Info.plist` sync; the security model is in `SECURITY.md`. Shared iOS/Mac app rules are in `../KeeForge/App/AGENTS.md`.

## Where Mac code goes

- AppKit controllers, presenters and panels, and the SwiftUI content of a sheet or panel that one of them hosts (new database, master key, group editor, …): `App/` here.
- SwiftUI screens hosted in a Mac window's content (detail column, inline editor, history, locked pages, Settings tabs, quick search): `../KeeForge/Views/**/Mac/`, or a `Mac*` file at a Views folder root, wrapped in `#if os(macOS)`.
- Mac SwiftUI glue that is not a screen (workspace host, column hosts, auto-unlock observer, sheet cancellation): `../KeeForge/App/Mac*`.
- `@Observable` models: `../KeeForge/ViewModels/Mac*`, free of AppKit and SwiftUI, tested in `../KeeForgeTests/`.
- Services: `../KeeForge/Services/AppSupport/Mac*` and `../KeeForge/Services/SSHAgent/`.
- The `Mac` prefix means Mac-only, except `MacAppSuggestionService` and `MacAppSuggestionBanner`, the iOS "get the Mac app" banner.

## Ownership

- `AppDelegate` owns the app-wide models and controllers and installs the list hooks when it builds the shared models. No Mac code reads or writes `activeSession`/`activeSessionID`.
- `MacWindowCoordinator` is the only writer of top-level frames and the restoration topology. It owns one app-level `TOTPEnrollmentCoordinator`, bound to the database window targeted when a link arrives or to the database chosen in the Databases window, and one `PasskeyImportCoordinator`, bound to the window targeted when an import arrives, or else to the first window whose session unlocks or that becomes key while unlocked. That window's `MacDatabaseRootView` presents both from one sheet and one alert (`incomingAlerts`), or the Databases window's while none is bound. Later focus changes never retarget either.
- `DatabaseWindowController` holds its session for its whole life and never looks another one up. It registers once with `MacDatabaseWindowRegistry` (through the coordinator, before it is shown); a committed close unregisters it, retires that session and releases the controller. List removal force-retires the session and the coordinator closes its window.
- The root host stays mounted across lock and unlock. Neither it nor the column hosts bridge SwiftUI toolbars or titles: the unlocked window's toolbar is the native `MacWorkspaceToolbar`, and a locked window has none.
- `MacDatabaseCommandTargetResolver` picks the window a database command acts on, for validation and again at dispatch; `AppDelegate.supplementalTarget` and each controller's `isCommandTarget` gate both use it. New Database, Open Database File and Connect to Server are launcher operations that ignore session state. `DatabaseCommands` owns enablement and actions; presentation commands only raise workspace request counters. Find is a window concern: the controller focuses its toolbar's search field directly.

## Invariants

### Windows, launch and quit

- Incoming URLs queue in `MacWindowCoordinator` until startup, and database opens queue in `MacApplicationRouting` until the launch presentations are dismissed. The transition notice and What's New are presented once per launch from the Databases window; the notice suppresses What's New and Quick Launch for that launch.
- Window restoration runs once, after the launch presentations and before queued or Quick Launch opens. It recreates windows only with new locked sessions, registered as restoring so `admitsAutomaticUnlock` refuses until the user clicks or types in the window or opens that database explicitly; becoming key during launch does not count. Restoration takes precedence over Quick Launch, and a launch URL for a restored database fronts its window. Nothing is recorded until restoration has run.
- Quit settles each window's unsaved write before termination (`MacWindowCoordinator.requestTermination`). A window whose editor holds unsaved fields is asked first, through the editor's own lock prompt, and the quit goes on once that window has locked; Keep Editing cancels it. For the remaining windows every answer is collected before anything is written, and any cancel or failed save cancels the quit with those sessions untouched. Only a quit that proceeds records the pre-quit topology and freezes the record, removes attachment previews and clears the clipboard copy KeeForge still owns; it locks no session. A cancelled quit changes nothing. Every `NSApplication.terminate`, logout and restart reaches `applicationShouldTerminate`; only a force quit, crash or kill skips it (`SECURITY.md`).
- The database window's minimum height (620) must stay clear of `MacSheetMetrics.maxHeight` (560, `../KeeForge/Extensions/PlatformCompat.swift`): a sheet is anchored under the toolbar. Raise them together. The shorter Databases window instead grows to fit each sheet it begins (`DatabasesWindow`).

### Workspace

- Native split items own widths and collapse state through `NSSplitView` autosave, one name per database (`MacWindowRestorationStore.splitViewAutosaveName(for:)`). Never retain database contents to preserve layout; release the controller on lock or replacement. Column widths and divider positions use the split view's arranged-column coordinates: AppKit may inset a controller's content inside its column, so those inner frames cannot define a saved width or full-height extent.
- The split runs under the titlebar and each column insets from its own safe area. The host adds no top inset, and each item keeps `allowsFullHeightLayout`: without it a sidebar collapsed while one of its rows was first responder never shows again.
- Never make the window key or change first responder during a content update. The one exception is unlock: each new toolbar's search field takes focus once when it first lands in the window (`MacInitialFocus`), without making the window key.
- The window controller clears its `MacUnlockFormModel` on unlock, on every new lock cycle (including Cancel while opening) and on invalidate.
- `MacObservation` read and effect closures capture their owners weakly. The SwiftUI detail host observes saving disablement and the accent tint itself, because SwiftUI environments do not cross a representable into independent hosting roots. The AppKit sidebar and entry list disable their views while saving or while the inline editor is open (`MacWorkspacePresentation.freezesWorkspace`).
- Light/Dark is app-wide: `MacAppAppearance` sets `NSApp.appearance`, and no window, sheet or hosting root pins its own.
- Each sidebar and entry row's identifier sits on its title text, because XCUITest drops a table cell's own identifier (`../KeeForge/Views/AGENTS.md`).
- The entry list applies edits, renames, creation, deletion and resorting to rows in place, so row views, selection and scroll survive; only switching to another list reloads the table. Usernames and the password rating are resolved when a cell is configured, so rows never drawn never resolve field references or decrypt a password.
- A pick does not outlive its row: `dropHiddenPicks` drops picks the list stops showing when the list applies a change and again before Delete or Move acts, so the header count, summary, confirmation and action agree. Bulk Delete takes the same `PendingDeletion` confirmation and save as a single delete.
- Verification-code rows share one timer that runs only while such a row is listed, the view has appeared and the session is unlocked; every stop resets `MacVerificationCodeClock`'s cache. A row that gains or loses a code is reloaded so its cell class changes. The copy button goes through `DatabaseCommands.copyVerificationCode(entryID:)` only.
- Row-menu copies go through `DatabaseCommands` with the window controller's `isCurrent` recheck; a username takes the device-owner gate when its references reach a protected value. Row-menu selectors must not reuse a main-menu command's selector, or the table's controller intercepts the menu-bar command.
- Sidebar navigation is selection on `DatabaseViewModel.workspace`, never a pushed stack. `GroupListView` never renders on macOS.
- `MacWorkspaceToolbar` item identifiers are the accessibility identifiers the UI tests query; each item's view carries the same one. Every item is disabled while saving; search and New Entry are also disabled while the inline editor is open, and Lock never is.

### Sheets and alerts

- Sheets and the native Move/Restore picker belong to the window controller's `MacWorkspaceSheets`; native confirmations and errors to `MacWorkspaceAlerts`, never to a row or column. The presentation object belongs to its `DatabaseWindowController` and resets on lock or window invalidation (sidebar expansion excepted), releasing forms and invalidating old cloud-reconnect completions.
- Both presenters reject callbacks from an old lock cycle and end attached sheets top-down. A sheet request waits until the preceding sheet has detached. Teardown cancels registered hosted work synchronously without cancelling database writes.
- Master-key, encryption and import sheets register their cancel paths with `MacSheetCancellationScope`, which ends them even if SwiftUI disappearance is delayed.
- A native sheet's form is SwiftUI content in a `MacFormSheetController` shell, which sets its size under `MacSheetMetrics.maxHeight` and its initial focus once; focus is never set from a SwiftUI update.
- Alerts on one window go through one `MacAlertQueue`, which holds an alert raised while another is up or detaching instead of dropping it, and ends unanswered, with every queued request, on window close and controller invalidation. Removal rechecks unsaved work after confirmation; the database window path also rechecks controller identity.
- The browser bridge's pairing, failure and save alerts are sheets on the Databases window (`MacBrowserBridgePrompts`), so they appear with every database window closed or locked; fronting it unlocks nothing. The refusing button holds Return and Escape and takes initial focus; the granting one has no key, refuses focus, and stays disabled for 1.5 seconds after the alert is shown, so a click or key aimed at what was there cannot grant. A pairing or save that ends without an answer (timeout, browser gone, bridge off, cancelled task) withdraws its alert as a refusal. The Databases window's alert queue drops its alerts unanswered on close, so the shell declines a shown or waiting save alert itself.
- The bridge's reveal selects an entry only while its database is unlocked with no unsaved editor. Its reveal and unlock do not count as deliberate focus, so a restored window keeps its automatic unlock held back.
- Both security sheets (master key, encryption) finish an uncertain write with Done and never repeat the completed operation.

### Recovery and removal

- Local-save recovery is available from Database Settings even for a locked database, over the same captured receipts as iOS; the Mac discard confirmation is a native alert with Cancel as the default.
- File ▸ Cloud Recovery opens the Databases window's recovery sheet without a listed or unlocked database, so an unfinished creation stays reachable before registration. It uses the existing launcher sheet owner, respects an in-flight creation or connect request and closes with Done.
- Native removal locks a clean session before the asynchronous registry removal, refuses unsaved work again at dispatch, and awaits the storage outcome before completing. Recovery or unconfirmed publication keeps the reference and offers its existing recovery surface.

### Menus and Settings

- The Settings window cannot become main, so database commands keep targeting the database window behind it, and it reads no window's session; the SSH Agent tab shows the database picked in its menu, or the first unlocked one until the user picks. Mac activation notifications replace scene-phase reads for enrollment expiry and AutoFill status.
- The File menu includes Close Window (Cmd-W). The macOS lock guarantee and `MacWindowCloseGuard` assume that shortcut exists.
- Every item is disabled when it cannot apply (locked, read-only, no selection). Enablement for Edit and Delete comes from the same view-model properties the action uses.
- Copy Password goes through `EntrySecretAction` and revalidates after authentication that the originating window still owns the same session.

## Tests

Mac behaviour lives in `@Observable` models and AppKit controllers tested headless from `../KeeForgeTests/` (root `AGENTS.md`, "macOS tests"), in the class named after the type. Native interactions with no unit seam go to `../KeeForgeMacUITests/AGENTS.md`. Mappings the names do not give:

- `MacWindowCoordinatorTests`: window effects of routing and restoration, quit settling and its clipboard clear, Remove from List from a locked window, Lock All Databases, the launcher's row actions through the list, and the browser prompts' window shell.
- `DatabaseWindowControllerTests`: window layout and lifetime, the unlock form's clearing, inherited appearance and sheet close wiring.
- `AutoLockTests`: the clipboard scrub on lock and quit. `EntrySecretActionTests`: password copy from the menu and rows.
- `MacEntryDropTests`: entry drops onto groups; the outline and table wiring is in the two controller classes.
- UI suite only: arrow keys and clicks in the lists (`MacListKeyboardNavigationUITests`, `MacSmokeUITests`), and divider restoration across lock cycles (`MacSmokeUITests.testSidebarWidthSurvivesRepeatedLockUnlockCycles`), which needs native split-view layout.
- Removal tests join the actual removal before checking session or window retirement.
