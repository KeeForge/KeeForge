# KeeForgeMacUITests

**Scope:** an XCUITest smoke suite for the native macOS app (scheme `KeeForgeMac`), plus four opt-in classes, the captures `MacScreenshotAuditUITests` and `MacAppStoreScreenshots`, the site sweep `MacSiteSweepUITests` and the release's browser extension check `MacExtensionReleaseUITests`, that skip unless their environment variable is set. It is a thin layer by design; see "macOS tests" in `../AGENTS.md`. The fix workflow, launch environment, and fixtures are shared with `../KeeForgeUITests/AGENTS.md`.

## Running

```bash
xcodebuild test -project KeeForge.xcodeproj -scheme KeeForgeMac \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:KeeForgeMacUITests/MacSmokeUITests
```

- The suite runs on the Studio only when explicitly selected; Xcode Cloud does not run it. It drives real windows and takes screen and keyboard focus, so it needs an unlocked, active login session; with the screen locked it fails with "Failed to activate application (Running Background)".
- It needs Automation Mode. If `automationmodetool` (no arguments, read-only) says enabling it requires authentication, the runner prompts and, unattended, fails with "Timed out while enabling automation mode" after running zero tests. Zero tests run is a failure, not a pass.
- A disposable macOS VM gives it a clean, always-unlocked session. The app's App Group and AutoFill entitlements are restricted, so it launches there only if the development profile lists the VM's provisioning UDID ("No matching profile found" from AMFI otherwise). In a freshly booted VM the app's first launch comes up disabled and the first test fails ("Database list did not select a row"), so launch the app once before the tests.
- The release tour (`../TourUITests/AGENTS.md`) has its own target, which shares `MacUITestCase` and `MacBrowserBridgeSupport`; it also covers the extension in Firefox and a verification-code fill.
- `MacSmokeUITests` is the required local release smoke (`prepare-release` skill).
- Split geometry autosaves into the app's defaults under `MacDatabaseWorkspace.<database UUID>`. Fixture databases get new UUIDs on each seeded launch, so no test inherits a collapsed sidebar from an earlier run; unit tests hosted by the app write none.
- `MacScreenshotAuditUITests` skips unless `TEST_RUNNER_SCREENSHOT_AUDIT=1` is set; `TEST_RUNNER_SCREENSHOT_AUDIT_DARK=1` switches its captures to dark. Both must be real environment variables on the `xcodebuild` process: a trailing `KEY=value` argument is a build-setting override that never reaches the runner, and the class skips silently.
- `MacAppStoreScreenshots` skips unless `TEST_RUNNER_APPSTORE_SCREENSHOTS=1` is set. It captures the Mac App Store screenshots from `demo.kdbx` in a 1440x900 pt database window, sized with `-ui-testing-database-window-size` because XCUITest corner drags do not resize windows on macOS 27. `-testLanguage` does not reach a macOS app, so a localized capture sets `APPSTORE_LANGUAGE` and `APPSTORE_LOCALE` (`ja`, `ja_JP`) in the runner environment.

### Browser bridge suites

`MacBrowserBridgeUITests` drives the real embedded host with `../BrowserExtension/tools/e2e-client.mjs`; `MacBrowserExtensionUITests` loads the shipped extension into a disposable headless Chromium with `e2e-browser.mjs` (`../BrowserExtension/TESTING.md`).

- The runner is App Sandboxed, and the host cannot get a sandbox of its own as a descendant of it: it inherits the runner's sandbox environment and macOS raises a container consent alert ("“(null)” differs from previously opened versions") that blocks every later host launch until answered. So the test starts the driver through `NSUserUnixTask` from the runner's Application Scripts folder, outside the sandbox.
- Install the launcher once per machine, and again when `e2e-client-launcher.sh` changes, since it starts only the drivers it lists: `mkdir -p ~/Library/Application\ Scripts/com.keevault.app.uitests.xctrunner && cp BrowserExtension/tools/e2e-client-launcher.sh ~/Library/Application\ Scripts/com.keevault.app.uitests.xctrunner/keeforge-e2e-client`. It needs Node at `/opt/homebrew/bin/node`.
- The extension suite needs a Chromium-family browser: `TEST_RUNNER_KEEFORGE_E2E_BROWSER` (an executable; never falls back), else one in `/Applications` or `~/Applications`, else Chrome for Testing installed with `npx @puppeteer/browsers install chrome@stable --path ~/Library/Caches/KeeForge-E2E`. None is a failure, never a skip.
- Both fail first, naming the cause, when a system alert covers the app, the launcher is missing, or the host does not answer within 10 seconds. A failure of the extension suite attaches the driver transcript and a CDP page screenshot; screenshots never use `screencapture`.
- The bridge does not skip the device-owner gate under `-ui-testing`: it denies a fill when the owner cannot be authenticated. Both suites launch with a five-minute grace period, which makes each unlock the authentication, so they prove the release inside the grace period, not the Touch ID prompt.

- `MacExtensionReleaseUITests` skips unless `TEST_RUNNER_EXTENSION_CHECK=1` is set. It is a required release gate (`gates.browserExtension`) and never runs in CI. Run it only through `../scripts/extension-check/run.py`, in a disposable VM: it sets up browsers in the account's real `~/Library`. For each browser in that script's `BROWSERS` (Chrome, Firefox and Brave) it sets the browser up from KeeForge, pairs, and fills a login; to add a browser, add a row there. The app and the extension are released separately, so the script takes them separately and records both: check an app candidate with the extension versions the stores hold, and an extension release with the latest released app. Some browsers have further cases: nothing creates the folder Firefox reads, or Chrome's folder for Brave, so setup uses New Folder; a Brave setup made with 1.24.0; setup with the folder there; and Chrome connecting after Brave is removed. Extension builds load unpacked, the Chrome one with the development key, since stores assign the ID. Brave and Firefox read the manifest KeeForge installed; Chrome gets a copy of it in a temporary profile. The script needs a signed build and a 1.24.0 app. The tests depend on each other's state, so none runs alone.

- `MacSiteSweepUITests` skips unless `TEST_RUNNER_SITE_SWEEP=1` is set. It checks the app's `matches` and `credential` replies for every login origin in `../BrowserExtension/tools/site-sweep/sites.json` against `entries.json`, attaches the result as `app-sweep`, and fills the live Instagram page in Chrome through `site-sweep/sweep.mjs` without submitting it (`../docs/specs/2026-12-22-extension-site-sweep.md`).

### What this suite cannot check

Verify these by hand: the Touch ID prompt and whether its activation change closes Large Type, dragging a split divider, and a forced Light appearance on a Dark system. Under `-ui-testing` no window restores and no key is stored, so restored windows and the Touch ID unlock layout are unit-tested only.

When adding a test, say in its or its class's comment why a unit test cannot reach it. Decisions, wording, menu gates and row content belong in `../KeeForgeTests/`.

## Invariants

### Launch

- `-key value` argument pairs can sit on either side of the bare `-ui-testing` flag: argument-domain parsing takes the next token as a flag's value only when it does not start with `-`.
- `-ApplePersistenceIgnoreState YES` stays in the base launch. Without it state restoration can restore a session with no windows and no main window ever appears.
- The Mac suite relies on the session's English locale and passes no `-AppleLanguages` / `-AppleLocale`: on macOS 27.2 that once made the WebDAV smoke tests' app open no window. `MacAppStoreScreenshots` passes them for its localized captures, which open normally on macOS 27.2.1.
- To capture the app's own windows, launch with `-KeeForge.blockScreenCapture NO`, placed as above. The app excludes its windows from capture by default, so a capture is blank or shows whatever is behind the app.
- Under `-ui-testing`, revealing or copying a protected value never asks for Touch ID or the login password: `BiometricService.canAuthenticateDeviceOwner` reports no device-owner authentication, so the gate is skipped, because XCUITest cannot answer the system prompt. A reveal that shows nothing in a test is therefore never a pending prompt; look for a click that missed. `MacPasswordAuthBoundaryUITests` launches with `UI_TEST_DEVICE_OWNER_AUTH_PENDING=1`, which re-arms the gate with an authentication that never completes. Without it, immediate disclosure reads as a leak.
- `MacScreenshotAuditUITests` opens database windows at 1080×700 pt content, then relaunches with the 900×620 minimum for its minimum-width capture and asserts the resulting frame. Corner drags do not resize windows on macOS 27.
- Under `-ui-testing` the app restores no windows on launch and records no window topology, so one test's windows never reappear in the next (`MacWindowLaunchOptions`). Each database window it opens starts at 1080 x 700 pt content, or at the size given by `-ui-testing-database-window-size <width>x<height>` (for example `1440x900`); a malformed value is ignored. A second window cascades from the frontmost one.

### Queries

- Each database window is `database.<UUID>`, titled with the database name; its accessibility title adds the unlocked subtitle after an en dash. A locked window has no toolbar.
- Sheets and alerts attach to the window, or to its topmost sheet, not to the column that asked. Confirmations are native `NSAlert` sheets: query `window.sheets.buttons["workspace.delete.confirm"]`. A failed save from the inline editor shows Save Conflict over the window with the editor still open; Cancel (`save-conflict.cancel`) or Escape leaves the draft unsaved, and the status card then offers `save-conflict.resolve` or Retry Save.
- The Database Settings tab row (`database-settings.tabs`) is a tab group: query it as `.any` and match its radio buttons by label. Sync shows only for WebDAV and FTP.
- Move to Group rows are `move-picker.group.<UUID>` texts whose `value` is the group name; Move stays disabled until a group other than the current one is selected.
- Toolbar item identifiers sit on the controls, so `app.buttons[identifier]` finds them; the search field is `app.searchFields.firstMatch`, split dividers are `app.splitters`. Lock, Database Settings and Sync Now are buttons on the sidebar's status card and appear in the toolbar only while the sidebar is hidden.
- The toolbar controls and search field are disabled while a save runs, so typing right after a delete or edit is lost: wait until the field is enabled.
- Scope queries to a window. `MacUITestCase.databasesWindow` is the Databases window, `databaseWindow(named:)` one database's window and `databaseWindow` the only one; never use `windows.firstMatch` or the largest window. The database list exists only in the Databases window, so a launcher row never proves a database locked or opened: check the database window (`waitForLockedState(in:)`, `waitForVaultToUnlock(in:)`).
- A single click on a Databases-window row only selects it; double-click, Return or the row menu's Open opens or fronts its window. There is no Open button. The window's alerts queue one at a time.
- Escape on a database window's unlock page closes that window and shows the Databases window. Launch presentations (transition notice, What's New) and the verification-code destination prompt appear on the Databases window. Database menu commands are disabled while the Databases window is key; with Settings key they act on the last focused database window.
- Front a particular window with its Window-menu item (`chooseMenuItem(_:inMenu:)`, `showDatabasesWindow()`): cascaded windows overlap, so a click on the one behind can land on the one in front. Keyboard focus is app-wide, so `waitForKeyboardFocus` on a control also proves its window is key.
- Vault rows are not buttons, although the same `group.navlink` / `entry.navlink` identifiers are buttons on iOS (`../KeeForge/Views/AGENTS.md`). Never query them through `app.buttons`. Use `MacUITestCase.openGroup`, `openEntry` (which also waits for the detail title), `clickFirstRow` (returns the clicked title), or `rowQuery(identifier:)`.
- XCUITest drops a table cell's own identifier, so every row's identifier (sidebar outline, entry table, Databases list) sits on its title `StaticText`, whose `value` is the title alone. Match a row by its exact title; its username and folder are separate texts. Search and tag results use `search.entry.navlink` instead of `entry.navlink`.
- A sidebar rebuild after a delete or restore is asynchronous: wait for the new rows before querying them. The Recycle Bin is the last section (its header, then Deleted Entries as the bin group's own `group.navlink` row, then deleted groups); an empty bin has no section. A section's fold chevron is a button with no identifier, labelled Hide or Show.
- ⌘-click extends the entry selection and Escape ends it. Double-click and Return open the editor. A drag starts from a row title with `click(forDuration:thenDragTo:)` and drops on a sidebar title.
- `waitForVaultToUnlock` waits for a `group.navlink` row in the window (toolbar buttons can collapse into the overflow and prove nothing); `waitForLockedState` needs the unlock field with neither those rows nor the outline, which is meaningful only because unlock detection finds the same rows.
- Most SwiftUI `Text` reports through the AppKit `value` attribute with an empty `label`. Read text with `displayText(of:)` and wait with `waitForDisplayText(_:identifier:)`, which re-queries every pass: reading a property from an element a rebuilding view has replaced fails the test.
- Table rows scrolled out of view still match. Click only a hittable match with a real height, as the row helpers do.
- Match a context-menu item as an enabled, hittable `menuItems` element, never `firstMatch` on its title. The menu bar holds disabled items with the same titles; `firstMatch` picks one, clicks nothing, and leaves the context menu open and the window modal.
- A SwiftUI `Toggle` in a form is a switch, not a checkbox: query `app.switches` and read its state as a number (`value as? Int`), not the string iOS reports.
- While the inline editor is open the sidebar, the entry table, search and New Entry are disabled, as during a save: wait for the search field to be enabled after Save or Cancel. Its alerts are window sheets.
- A new entry's password field is plain text (`textFields`); an existing entry's is secure until revealed. Protect Field (`entry-edit.custom-field.protection.N`) is a button whose `isSelected` is the protection. The Set Up sheet's link field is a text view. The generator popover is `app.popovers`; its suggestion's text is in `value`.
- The Large Type panel (`large-type.panel`) and the Password Generator panel (`password-generator.panel`) are separate windows: query them with `app.descendants(matching: .any).matching(identifier:)`. Quick Look is the system panel with no identifier; a change in the count of `app.windows` and `app.dialogs` shows it. Never read the preview's temporary file from the runner: it lives in the app's container, and touching another app's container raises a privacy prompt that stalls an unattended run.
- Scroll the scroll view that contains the target (`scrollIntoView(_:in:)`). `app.scrollViews.firstMatch` is usually the sidebar or a list, not the editor or entry detail, and scrolling it leaves the target where it was.
- A control touching the window's bottom edge reports hittable, but a click there misses it. Scroll it clear of the edge first.
- XCUITest drags do not move split-view dividers on macOS 27, so resizing a column is a manual check. Width restoration needs `testSidebarWidthSurvivesRepeatedLockUnlockCycles` plus that manual check.
- Toolbar buttons, `lock.button` included, can collapse into the "more toolbar items" overflow, where they are menu items matched by label. Use `clickToolbarButton(identifier:overflowLabel:)`, and detect the unlocked state from vault rows as `waitForVaultToUnlock` does. With the sidebar hidden there are no `group.navlink` rows, so `waitForVaultToUnlock` cannot pass until it shows again.
- Settings can never become main, so XCUITest reports it as a dialog: query it as `MacUITestCase.settingsWindow` (`app.dialogs["settings"]`), never `app.windows`.
- The Settings window reopens on the tab used last in this process only (not across launches); a fresh window starts on Security. Select a tab with `selectSettingsTab(named:)`, which clicks the Settings toolbar item by its label; the `settings.tab.*` identifiers sit on tab content, not on the toolbar item.
- Closing a database window locks and retires its session (`MacWindowCloseGuard`), even with other windows open, and the app keeps running with no window. A test pressing Command-W in a database window must expect the window to close and its database to lock; the Databases window reopens it in a new, locked window. Removing a database from the list closes its window.

### Screenshot audit

- Captures come from each window's own content through ScreenCaptureKit. `XCUIElement.screenshot()` and `XCUIApplication.screenshot()` capture the screen region and return whatever is in front.
- The runner (`KeeForgeMacUITests-Runner`) needs Screen Recording permission, under System Settings > Privacy & Security > Screen & System Audio Recording.
- A capture that cannot be taken is listed in the `00-skipped-captures` attachment instead of attaching the wrong pixels. A short export is a harness problem, not a missing screen.
- Captures are forced light or dark through `-KeeForge.appearanceMode`; the host appearance does not decide.
- A sheet's pixels are in its parent window's image, so capture the parent. ScreenCaptureKit finds no window record for a context menu, and system panels (Quick Look, Save and Open) are not captured; list what cannot be taken as skipped.
- Send keyboard-driven captures (⌘F, ⌘,) before opening a sheet: on a shared machine dismissing a modal sheet can hand the foreground to another app, and later shortcuts miss KeeForge.
- Never end or relaunch with an unsaved draft: quitting prompts and stalls the teardown. Save again, or close the window and choose Don't Save, first.
- A database window's save never creates a pending upload (only AutoFill saves do), so those status-card states cannot be captured here.
- `testCapturePhaseNineStates` is the only pass without `-KeeForge.appearanceMode`: it picks the theme in Settings so the live app-wide change is captured, and must end on System Default because the setting persists for later suites.
- `UI_TEST_HIDE_SEARCH_RESULTS_COUNT=1` hides the `results:N` test overlay in captures; other suites read it as `search.results.count`.

## Fixtures

The bundle holds the shared `UITestFixtures` set listed in `../KeeForgeUITests/AGENTS.md`, plus the site sweep's `sites-main.kdbx`, `sites-hard.kdbx`, `sites.json` and `entries.json`; override `databaseFixtures` to choose. `kitchen-sink.kdbx` is the only one whose sidebar has a Tags section and, before any delete, a Recycle Bin.

## See also

- `../AGENTS.md`: "macOS tests", where Mac behavior gets tested
- `../TestFixtures/README.md`: fixture contents and passwords
