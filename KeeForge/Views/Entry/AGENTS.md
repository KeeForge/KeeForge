# Entry Views

**Scope:** entry detail, editor, history, attachments, icon picker, the entry lists, and the row-action state all three shells share. Folder-wide UI rules are in `../AGENTS.md`; read it first.

## Ownership

- `EntryEditViewModel` owns fields and payloads; `DatabaseEditorCoordinator` owns dirty registration, submission, completion, and Save and Lock (`../../ViewModels/AGENTS.md`). `EntryEditView` (iOS) forwards appearance, dirty, and conflict changes and turns completion into dismissal; every presenter closes through `onComplete`. On Mac, `Mac/MacEntryEditorView` draws the window presentation's `MacEntryEditorSession`, which owns the coordinator, so the view only forwards dirty and conflict changes.
- `RestoreRowAction` (iOS) and the Mac sidebar and entry list menus share recovery through `PendingMove.restoreOrChooseDestination`. Where the original group still exists, every shell also offers Restore to Group…, which always asks for the destination. Cancellation stages nothing.
- `PendingRowActions.swift` is the one source of delete-confirmation wording and move state for every shell, the Mac menu-bar Delete included; no path deletes without a `PendingDeletion`.
- Entry-row context-menu gates and effects live in `EntryRowActions` (`../../ViewModels/`), read by thin iOS SwiftUI items and by the Mac entry table's AppKit menu. Add or change an item there, not per shell. The iOS items hand an editor, `PendingMove`, or `PendingEntryIconChange` back to the caller instead of presenting, because the host differs per shell. Every menu groups them as copy, then edit, then delete. Open Parent Group is Mac only, in lists that span groups. Copy Verification Code and Change Icon are in the iOS menus only; the Mac has Edit ▸ Copy Verification Code and the detail's icon button.
- `EntryIconChangeSheet` is the one way to pick and save an entry icon on iOS, from the detail and the row menus.
- A duplicate saved from the search results or tag browser opens like a new entry: iOS pushes or selects it once its sheet has dismissed, macOS selects it in place.
- `EntryMergeView` is Merge into Entry… on both platforms over `EntryMergeViewModel`, which holds IDs and choices only. It swaps the two entries on request and confirms by itself, so there is no `PendingDeletion` for the recycled source; both passwords stay concealed until its reveal passes the device-owner gate.
- `EntryRowActions.canMove` (writable, not in the recycle bin) is the shared ordinary move/merge/duplicate/select/change-icon gate; Restore uses the session's separate recovery eligibility. The group-row move keeps its own gate in `../Group/GroupListView.swift` on purpose.
- `EntryListView` is the iOS search results and tag browser list. On macOS every list is the AppKit `MacEntryListViewController` (`../../../KeeForgeMac/App/`).

## Invariants

- `EntryDetailView` is iOS only. On iPhone it offers Lock (`lock.button`) beside Edit; at regular width the sidebar's Lock sits beside it, so the detail adds none.
- `Mac/MacEntryDetailView` reads values, reveals and copies only through `MacEntryDetailModel` (`../../ViewModels/`), never an `EncryptedValue`; the copy tick is `MacCopyFeedback`, whichever path copied.
- On iOS the detail and the history viewer put their fields in one `EntryFieldsCard` of label/value rows. A row whose content switches with state (the password reveal) keeps one top-level container: in a `List` a changed top-level view is a new row, and its `onDisappear`/`onAppear` would clear and reload the reveal without end.
- The Group row on the iOS detail pushes the group only in the compact stack.
- Entry rows in `EntryListView` and the group list are buttons, not `NavigationLink`s, so they carry no chevron; they still push `DatabaseRoute.entry` in compact and select in the regular shells. Each keeps its selection/navigation branch inside a concrete row container, so `List` identifies rows without constructing every match.
- In selection mode a tap toggles the row without opening it or offering context or swipe actions, and group, search and tag lists share the one session-wide selection.

### Closing a deleted entry

- `EntryDetailView` closes itself through `finishClose()` when its entry leaves the index. It runs at most once: both `onAppear`s can fire on one reveal and each `dismiss()` pops a level.
- While its editor is up, the entry-unavailable branch does not close: the vanished entry is the editor's own permanent delete, and the editor's `.deleted` completion drives the close. On the iPad detail root that branch's `onAppear` fires even under the pushed editor.
- A compact delete pops the detail together with its editor in one path change (`finishCompactEntryEditor`, `../Group/AGENTS.md`); an editor cancelled over an entry a sync removed closes the detail on the `onAppear` that follows. On Mac the inline editor replaces the detail, which mounts again once the editor closes and clears a vanished entry then.
- The iPad detail column passes `popsOnClose: false` and clears the selection in `onClose`. Its `dismiss` has nothing of this screen to pop and would pop the sidebar's stack instead. `MacEntryDetailView` clears the selection itself, once, while the session is unlocked and no editor is open.
- A deletion handed to a container passes the finished `PendingDeletion`, never the entry, so the per-entry soft/permanent choice is not recomputed against the wrong group.

### Custom icons

- `CustomIconsView` is shared by the entry picker and Database Details → General. iOS pushes it; both Mac hosts present it in a sheet, so on Mac it carries its own Done (`custom-icons.done`), disabled while a save runs. The session stages rename/delete edits and uses its ordinary save/conflict path. Rename cancellation stages nothing; deletion requires confirmation that live items and history fall back to defaults. Read-only sessions expose no mutations.
- Icon names are database content, not app preferences; naming upgrades KDBX 4.0 to 4.1 and the rename form explains this.

### Secrets, values, attachments

- A completed password reveal survives the editor for the same mounted entry: disappearance clears the plaintext, reappearance and a same-entry password edit refresh it without a new prompt. A session-key change conceals it; selecting another entry replaces the detail's identity.
- `EntryRowCopyActions` does not invalidate on disappearance, so a context-menu copy can finish after the menu closes. It still rejects a changed session, password, or entry.
- Attachment previews are plaintext temp files (`AttachmentPreviewFileStore`). On iOS cleanup runs from the Quick Look `onDismiss` and when the shown entry changes. On Mac every Quick Look and Share goes through the window's `MacAttachmentPreviewController` (`../../../KeeForgeMac/App/`) and its `AttachmentPreviewSession` (`../../ViewModels/`); a Mac view never writes or holds a preview file.
- Mac Large Type: the password row's button (`entry.password.large-type`) and View ▸ Show in Large Type both disclose through the reveal gate and hand the plaintext straight to the app's one `MacLargeTypePanelController`, which drops it on every close trigger. No view keeps the password. The Password Generator panel's controller likewise owns its model and drops it on close.
- iOS attachment rows are positional and carry `.id(attachment)`. Tests enumerate them by the `entry.attachment.<index>` prefix because SwiftUI collapses each row into one accessibility element; a shared row identifier would be shadowed. Mac rows keep `entry.attachment.<index>` on the clickable name; their buttons are `entry.attachment.quick-look.<index>` and `entry.attachment.share.<index>`.
- `EntryHistoryView` is iOS only. The Mac History sheet reads every value, reveal and copy through its session's `MacEntryDetailModel(.history)`: a version's protected values stay masked until the gated reveal, and the comparison shows only that one differs. Its copy ticks are the session's own, never the live detail's. The session closes on lock, a content change, another selection, a window reset and its own dismissal.
- The History sheet's values and "Now:" lines wrap short of the column because SwiftUI `Text` pushes a word down rather than leave one alone on the last line, and exposes no strategy to turn that off. Do not chase it in the row layout.
- `entry-detail.title` (a leaf `Text`) is how the macOS tests read which entry the detail column shows. `entry-detail.history` carries the stored-version count as its accessibility value.

### Editor

- Custom field reordering uses a List sheet containing field names only; field values never appear in reorder rows. Move Up and Move Down are also VoiceOver actions on each field's row. The view model owns order, including dirty tracking and save payloads.
- Additional URL rows use `EntryEditViewModel.additionalURLs`, with a named remove action for VoiceOver. Field names are stored as `KP2A_URL_<n>` (KeePassXC's first one is `KP2A_URL`) but are not shown to the user; the detail displays those URLs once, outside Custom Fields.
- `EntryEditView.body` is at the limit of what the CI Xcode type-checks. Put a new presentation in a `ViewModifier` (as `EntryAttachmentImporter` does), not inline, or the build fails only on CI.
- Every site that builds an `EntryEditViewModel` passes `knownTags` and the location's inherited tags. Both default to empty, so a missed site compiles and silently loses tag suggestions.
- Save and Save and Lock stay disabled while attachment files are being read, and while `canSave` is false; the lock prompt must never write an invalid form.
- A blank New Entry form offers Type (`entry-edit.template`) over `EntryTemplate`; a duplicate, a code setup and an edit do not. Unfilled template fields are placeholders: they write nothing and another choice swaps them out. The form hides the login fields for a template without them only while they are empty (`showsLoginFields`), so nothing hidden is ever saved.
- Edit-mode reveals and turning off custom-field protection are gated by `secretAccess`; a create-mode value was typed this session and stays ungated. Turning protection on conceals any revealed value. On Mac these gates are `MacEntryEditorSession`'s, and closing or locking drops every reveal.

### Mac inline editor

- ⌘S is File ▸ Save, which saves the open editor through the presentation; Return stays in the fields. The title takes focus once, when the editor opens (`hasFocusedTitle`); a redraw never moves the window's first responder.
- The group is a pop-up only for a new entry; an edited entry moves through Move to Group…. There is no Delete Entry, and Change Icon stays on the detail header.
- The Generate popover owns its own `PasswordGeneratorModel` and drops the suggestion when it closes.
- The Mac editor has no `entry-edit.totp.enter-key`, `entry-edit.delete`, `entry-edit.custom-field.move-up/down.N` or `entry-edit.totp.preview-copy`; Set Up… keeps `entry-edit.totp.enter-link`.
- Anything presented above the editor (popover, sheets, alerts, the file importer) is dismissed when a lock prompt arrives, so "Save your changes before locking?" is never hidden.

## Tests

- `SearchResultsDeleteUITests` and `SearchResultsMoveUITests` are in `KeeForgeUITests/EntryEditUITests.swift`. The row gates are `testEntryRowMove...` and `testEntryRowActions...` in `DatabaseViewModelTests`.
- `ProtectedCustomFieldEditorAuthUITests` covers the reveal and protection-removal authentication gates. On Mac, `MacSmokeUITests` covers the editor's focus, freeze, ⌘S, Escape, sheets and lock prompts, Large Type and Quick Look live; field moving has only unit coverage (`EntryEditViewModelTests`, `KDBXCompatibilityTests`).
- Editor saves keep passkey data and unknown XML the Mac editor does not show: `MacEntryEditorSessionTests`.
- Held completion behind a save conflict: `SaveConflictMergeUITests`.
- By hand only: the system file picker, and the Mac Quick Look panel and share picker themselves.
- The Mac History sheet is captured as `08b-entry-history` in `MacScreenshotAuditUITests`.

## See also

- `../AGENTS.md`: presentation hosts, the one-alert rule, identifiers, Mac form modifiers
- `../../ViewModels/AGENTS.md`: editor coordinator, `EntrySecretAction`, `AttachmentLoadCoordinator`, tag commit rules
- `../Group/AGENTS.md`, `../SearchAndTags/AGENTS.md`: the containers that host these lists
