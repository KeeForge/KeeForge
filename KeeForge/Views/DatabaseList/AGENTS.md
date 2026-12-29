# DatabaseList Views

**Scope:** the database list, creation, the per-database details hub, master-key and encryption changes, password import, credential import and export, export to Files, and the save-conflict alerts. Folder-wide UI rules are in `../AGENTS.md`; read it first.

## Ownership

- `DatabaseListView`, `DatabaseDetailsView`, `DatabaseCreationView`, `MasterKeyChangeView` and `EncryptionSettingsView` are iOS only. The Mac uses native sheets and alerts over this folder's view models (`../../../KeeForgeMac/App/`); of this folder's views it uses only the `.databaseExporter` bridge, `CredentialImportView` and the shared local-recovery content.
- `DatabaseDetailsView` is one screen with two contexts. From the list it gets the app's `DatabaseListViewModel` and an `onSelectKeyFile` closure (the list owns that importer). From an unlocked database it gets `sessionViewModel`, creates its own list view model, and must install the `autoFillEnabledRefreshHandler` bridge itself.
- With a session, nickname, read-only, and sync-policy edits route through the session so it refreshes its own copy of the reference.
- On macOS, Change Master Key and Change Encryption Settings are reached only from a window's live session. The launcher's settings have no session and offer neither.
- The details root is a hub of summary rows. A new setting goes into a page's section, never onto the hub. Row wording lives in the pure `DatabaseSettingsSummary`.
- The per-database AutoFill toggle goes through `DatabaseListViewModel.setAutoFillEnabled`, never the store directly, so disabling removes identities and enabling republishes the open session.
- `DatabaseExportPresenter` (iOS) stages a temp file that is deleted when the share sheet closes. `MacDatabaseExporter` writes only encrypted KDBX bytes to the picked URL, without a temporary file.

## Invariants

### Database list

- The badges and notices on both platforms' rows come from the pure `DatabaseRowStatusSummary`; keep identifiers on the same meaning on both. With Show Usage Stats off, a row says neither when its database was last opened nor when it last synced; sync warnings still show. On iOS a badge never truncates: badges move under the name, then one per line.
- On iOS rows move only in Edit mode (`moveDisabled` plus the shared `EditMode` binding). Otherwise the reorder gesture competes with the long-press context menu and XCTest waits on animations.
- `isSidebarColumn` is passed in by the host, not read from `horizontalSizeClass`, which a sidebar column reports as compact. It picks `.sidebar` over `.insetGrouped`; the grouped card renders darker than the column on iPadOS.
- On iOS, follow-ups to the pending-upload conflict alert, the database removal dialog, and a swipe action wait before presenting, because a dialog raised while the alert is dismissing or the cell is still open is dropped. Row dialogs stay attached to the row they act on. The Mac Databases window queues the same follow-ups natively (`MacDatabasesAlerts`).

### Details and the screens pushed from it

- Importers, sheets, the export presenter, and the file-facts task hang off the `NavigationStack`, not the hub: the hub leaves the screen while a page is pushed, which cancels its tasks and leaves it unable to present. That task is keyed on the session's `openTimeSHA512`, which every write through the session replaces, so file facts and backups refresh while the sheet stays open.
- The Encryption page and Encryption Settings are pushed as typed routes, so each push of the form starts from the file. A closure-destination link keeps its pushed view's `@State` across pops, and a route link does nothing on a page a closure link pushed.
- The read-only toggle is disabled for KDBX 3.1 and for a database with a hardware key configured, in both contexts; the savers reject both.

### Creation, key and encryption changes

- `MasterKeyChangeView` is pushed inside the details sheet, never a nested sheet. Its back button is hidden so Cancel is the only way out and the edge-swipe cannot abort mid-edit. Cancel and `onDisappear` call `cancelPendingChange()`, so a dismissal during authentication aborts instead of rekeying with cleared fields.
- A master-key save asks for a destructive confirmation and then device-owner authentication, which runs in `MasterKeyChangeViewModel.performConfirmedChange`, so nothing is written before both. An authentication failure other than a user cancel must surface as an error, not look like success.
- On Mac, Cancel, Escape and the parent's Done are disabled while the key or encryption change runs; lock or close ends the sheets and clears the typed fields but never cancels the write. A key file created there is written only to the save-panel URL, its buffer wiped, then read back and bookmarked.
- `EncryptionSettingsView` has no confirmation or authentication on purpose: the key does not change and the save keeps a backup. Back and interactive dismissal are disabled while it saves. The Mac sheet's Benchmark runs only when clicked; a selection change, Save or closing discards its result. One benchmark derivation runs at a time app-wide, none starts while that database saves, and Save waits for a running one to finish before re-encrypting.
- A master-key or encryption-settings warning completes that invocation and replaces Save with acknowledgement. Keep entered master-key material until acknowledgement or dismissal; field edits cannot re-enable a completed request.
- `DatabaseCreationView` blocks dismissal while creating; on disappearance `cancelPendingCreation()` clears secrets and closes the creation lifetime. A late cloud receipt is retained without registering or opening the database, and a cloud creation that already committed is not undone.

### Import and export

- `PasswordImportView` discards its preview on disappearance and on lock, and blocks leaving while importing. The Mac's `MacPasswordImportSheet` rechecks the workspace import guard on confirmation and discards plaintext on import, shell cancellation, and lock; the CSV is read once in place and never copied.
- `CredentialImportView` (iOS and Mac) reads the export once, discards its preview on disappearance, lock and shell cancellation, and blocks leaving while importing; Import is refused read-only and, on Mac, while an inline editor is open. Export to Another App confirms in an alert naming the database and what leaves it before `CredentialExportViewModel` authenticates; no screen shows a private key or a password. Every title, website and user name the import screen lists comes from the other app and is shown verbatim.

### Save conflict

- On iOS `SaveConflictAlertModifier` stacks four mutually exclusive alerts; on Mac the workspace's `MacWorkspaceAlerts` presents them. Acknowledging a failed merge puts the conflict alert back up; a merge failure is never a dead end.
- Active local recovery replaces the normal conflict's Merge/Reload promises with actionable Details and export; durable settlement resumes the existing conflict actions.

### Local save recovery

- Database Details lists pending local recovery independently of unlock and of the target SHA. Process-local owner notifications and foreground refresh both reload source and backup lists. Foreground refresh is the cross-process visibility boundary: Foundation's NotificationCenter is not an interprocess signal.
- Exports read a receipt-verified full encrypted source, restore no secrets even while locked, and need the source's original key when opened. Discard is a separate destructive confirmation over a captured snapshot; export failure never invokes or authorizes it. Its wording warns that abandoning key publication does not undo an installed key change.
- An unlocked session can also export its retained unsaved draft, encrypted with the session's key. That action sits outside the optional owner and source rows and requires the same unlocked, local, dirty session.
- Distinguish a known committed file from an unknown save outcome, and target-file durability from cleanup-record uncertainty. Known output supports a new explicit save without destructive record discard; neither acknowledgement nor activation resends the previous operation.
- The recovery content is shared with the Mac's Database Settings; each platform owns its confirmation and encrypted export presenter. Confirmation copy belongs to `PendingLocalRecoveryViewModel`, so a known commit is never described as an unknown write on one platform.
- Cloud Details links to Cloud Recovery (`../Cloud/AGENTS.md`) independently of a session, including when removal refuses pending journal ownership. On iOS, an explicit second confirmation allows removal of a database with verified encrypted recovery copies for unconfirmed uploads. Local recovery and source semantics stay separate.

## Tests

- Visual: `ViewRenderTests.testDatabaseListRows` renders every row state in each shipped language and three layouts (`scripts/render-views.sh`). Check it after changing row text or layout.
- The Mac forms of these screens: `MacMasterKeySheetTests`, `MacEncryptionSettingsSheetTests`, `MacPasswordImportSheetTests`, `MacDatabaseExporterTests`. `PasswordImportViewModelTests` is in `PasswordImportTests.swift`.

## See also

- `../AGENTS.md`, `../Cloud/AGENTS.md`, `../Components/AGENTS.md` (`SettingsSummaryRow`)
- `../../ViewModels/AGENTS.md`: rekey and re-encryption preconditions, conflict and merge policy
- `../../Services/AGENTS.md`: save paths, pending uploads, AutoFill allow-list
