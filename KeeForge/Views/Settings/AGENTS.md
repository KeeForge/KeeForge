# Settings Views

**Scope:** app settings (iOS summary root and pushed screens, macOS tabbed window), feedback, What's New, the Mac transition notice, the database-list tip cards, support surfaces, and the DEBUG-only AutoFill store inspector. Folder-wide UI rules are in `../AGENTS.md`.

## Ownership

- `AppSettingsViewModel` owns preference persistence and live effects, account loading and sign-out, and favicon cache clearing. `reload()` does not replay effects. Effects reach every stored session; database-specific content still uses the supplied session.
- Add a preference effect to the model with a headless test, not to a view `onChange`. `ci_scripts/validate_architecture.py` fails any `SettingsService.<property> =` assignment in `SettingsView.swift`.
- Every per-database AutoFill toggle goes through the `DatabaseListViewModel` passed in as `listViewModel` (`setAutoFillEnabled`), never `DatabaseListStore`. That instance carries the `autoFillEnabledRefreshHandler` bridge and the system-provider state, so this screen and the list's tip card cannot disagree.
- `MacSSHAgentSettingsTab` is shown only when the app put a `MacSSHAgentController` in the environment (`../../Services/SSHAgent/AGENTS.md`). `MacBrowsersSettingsTab` only renders `MacBrowserBridgeSettingsModel` (`../../Services/BrowserBridge/AGENTS.md`).
- `AppDelegate` runs the browser host installer's prompt-free repair once per launch when the bridge first listens, and only when `BrowserHostInstaller.mayRepairAtLaunch` allows it (an Applications folder, never translocated).

## Invariants

### Security and Privacy

- Security holds who can open a database and when (locking, biometric unlock, authentication); Privacy holds what other people and apps can see or find (covers, capture, clipboard, key file name, protected-field search). Both platforms split them the same way. Moved controls keep their `settings.security.*` identifiers.

### AutoFill settings

- A declined enable request is persistent footer text (`isAutoFillEnableRequestRejected`), never an alert, and the manual route into system Settings stays visible while the provider is off. The system can refuse the one-tap prompt and tears this sheet down when it closes.
- Copy Verification Code is iOS-only. The Mac extension supplies codes directly, and its timer-based clipboard clearing cannot outlive the extension process.
- Clear AutoFill Entries does not republish the open database; the user asked for an empty store.
- The macOS Databases footer saying suggestions come from one database at a time follows `DatabaseListViewModel.isAutoFillLimitedToOneDatabase`: more than one database selected and an enabled store that reports no incremental updates. The platform alone never shows it, and it stays hidden while the flag is unknown or the provider is off. macOS 27.0.1 reports incremental updates, so the footer is hidden there on the strength of the manager's additive save, which has not been checked against a written-to store (`../../Services/AutoFill/AGENTS.md`).
- The iOS root's AutoFill row says nothing about the system provider until its state is known, and the root refreshes that state itself.
- The macOS Security tab's Auto-Unlock with Touch ID toggle governs foreground automatic prompting in the app and biometric unlock in AutoFill through the existing shared preference.

### SSH agent tab

- The key list names entries and key fingerprints of one unlocked vault. The Settings window receives the resign-active privacy cover, and the rows are also hidden while `MacSSHAgentController.concealsKeyList` is true (another app is frontmost); any further vault-derived value on this tab has to honor it too.
- Toggles always write the selection of the database the rows were loaded from. Rows render only for the session they were loaded from, reload off the main actor whenever the agent, session, lock cycle or contents change, and drop a superseded result.
- Copy SSH Configuration copies without the concealed pasteboard marker: the `IdentityAgent` block holds no secret.
- Identifiers: `settings.tab.ssh-agent`, `settings.ssh-agent.{toggle,copy-configuration,database-picker}`, and `settings.ssh-agent.key-toggle.<entry-uuid>`.

### Browsers tab

- Only browsers this Mac has get a set-up row; Repair rewrites through the installer's repair without a panel, and a cancelled folder panel shows no message.
- Removing a paired browser, or all of them, asks in an NSAlert sheet; the confirmed action captures what it removes when asked, so the alert's dismissal cannot change it. A thrown removal shows a line under the list.
- A pairing that could not be saved is reported by the bridge's alert (`../../../KeeForgeMac/AGENTS.md`), not here. Every show of the Settings window clears the installer and removal messages (`reload()`).
- Identifiers: `settings.tab.browsers`, `settings.browsers.{toggle,host-list,paired-list,remove-all}`, `settings.browsers.host.<browser>.{set-up,repair,remove}`, `settings.browsers.paired.<client-id>.remove`, `settings.browsers.remove.confirm`.

### Layout

- Every Mac tab lays out on the shared `MacSettingsForm` grid at one window width; its height follows its content up to `MacSettingsLayout.maximumHeight`, past which it scrolls. A fresh controller selects Security; the retained one keeps its selection across close and reopen.
- Every Mac settings caption (Settings tabs, Database Settings, Change Master Key, Encryption Settings, Connect to Server, New Database) uses `macSettingsCaptionStyle()`. A caption is one sentence of at most two lines at the Settings width; a caveat that still matters (Universal Clipboard, screen-capture limits, quick search's unlock rule, the manual sync policy) moves into a `MacSettingsHelpButton` popover at the row's trailing edge, never dropped. Help buttons carry an accessibility label and a `.help` identifier.
- Disconnect Server and Clear AutoFill Entries use NSAlert sheets; only an accepted confirmation calls the model.
- The screen-lock checkbox is checked and disabled. The strict background-policy checkbox and delay are separate from inactivity; Immediately preserves existing behavior.
- The support section stays inline on the iOS root; a tip jar behind a row is not seen.
- A direct-download build must not show the StoreKit tip jar (no receipt to purchase against); it links to GitHub Sponsors. Only that build has the About tab's Updates section (`settings.updates.{automatic-checks,check-now}`), whose toggle writes Sparkle's own setting so it always matches what the updater does.
- `MacTransitionNoticeView` copy is static. It must read correctly whether the list behind it is intact, stale, or empty, so it never names a database or a count.
- `MacShortcutRecorder` sets the controller's `isRecordingShortcut` so the live global shortcut is released while recording.
- What's New rows with a link are `.contain` containers so the link stays individually actionable; others combine.

### AutoFill store inspector

- Both inspector files are wholly `#if DEBUG`, shown only for the `-autofill-store-inspector` launch argument. It reads store metadata only, never vault contents, and enumerates off the main actor.
- A pending, unanswered, or failed read renders its own status or error, never a zero count. An unreadable store reports read status `unreadable` and how many objects came back as `autofill-inspector.unreadable-count`; `autofill-inspector.total-count` exists only for a readable store.
- Enumeration is not readable everywhere: a simulator's was recorded as empty even though writes persist, and macOS 27.0.1 and a physical iPhone on iOS 27.0.1 return private objects without `ASCredentialIdentity` conformance once the store is non-empty. Inspector counts are meaningful only on a physical device, which is why `AutoFillStoreUITests` runs on one, and per-database attribution only where its store returns readable identities.

## Tests

- `SettingsWindowControllerTests` covers the native tabs and the confirmation effects, including both browser removals against a real controller and store. The one-database footer condition is in `DatabaseListViewModelTests`; the SSH key list and its concealment in `MacSSHAgentControllerTests`. The SSH Agent and Browsers tabs have no UI test.
- `AutoFillStoreUITests` needs a provisioned device.

## See also

- `../AGENTS.md`, `../Components/AGENTS.md` (`SettingsSummaryRow`, `tipBannerCard()`)
- `../../ViewModels/AGENTS.md`, `../../Services/AutoFill/AGENTS.md`, `../../Services/AppSupport/AGENTS.md`
- `../Cloud/AGENTS.md`: Cloud Recovery, which the cloud account settings link to without a session
- `../../../AutoFillExtension/AGENTS.md`: where macOS suggestions cannot aggregate across databases
