# Group Views

**Scope:** post-unlock browsing on iOS and iPadOS (`GroupListView`), the group editor, and the group icon and move-destination pickers. Folder-wide UI rules are in `../AGENTS.md`; read it first.

## Ownership

- `GroupListView` is iOS/iPadOS only. A feature added here needs its Mac counterpart in the native sidebar and entry list (`../../../KeeForgeMac/AGENTS.md`).
- New Entry, Duplicate, and Edit Group open through `viewModel.workspace.present(_:)`; the shell presents the editor (`../../App/AGENTS.md`, Layout changes).
- `GroupEditView` only collects fields; `DatabaseEditorCoordinator` applies fields and a pending parent change in one draft before one save and owns dirty state, Save and Lock, and completion (`../../ViewModels/AGENTS.md`).
- Recycled group rows expose the shared Restore action on every shell; the Recycle Bin itself is excluded. Where the original group still exists, they also offer Restore to Group…, which always asks for the destination.
- The iOS pickers (`GroupIconPickerView`, `MoveToGroupPickerView`) report a pick and dismiss. The caller mutates and saves; cancelling writes nothing. `MoveToGroupPickerView` is also the New Entry destination picker, with its own title; options are resolved when the sheet is built, not when the menu was tapped.
- Each root tile pushes `DatabaseRoute.collection`, a `GroupListView` with `collection` set. The iPad sidebar keeps its own stack, so it passes `onOpenRoute`; compact appends to `workspace.navigationPath`.

## Invariants

- On iPhone a created entry replaces its editor on the stack in one path change (`finishCompactEntryEditor`), and a delete pops the deleted entry's screen with it. Never pop the editor and push or pop the detail as two navigation changes: iOS 26 drops the second.
- Group rows keep navigating while entry bulk selection is active. The root list hosts one selection control set for its own rows and inline search results; a picked destination moves the selected entries through one save.
- From iOS 26 on iPhone, selection mode lives in the bars like Notes (`EntrySelectionChrome`): search and New are hidden and the count is the title. Select All covers the movable entries this screen lists, not search results. iPad, earlier releases and tag lists keep `EntrySelectionBar`, with the same Delete and confirmation; macOS has the entry list's native bar.
- On iPhone the root's title uses `.toolbarTitleDisplayMode(.inlineLarge)`, so it sits level with Lock, Sort, and More rather than under them. A custom leading toolbar item does not work: the bar keeps that item at its first, tiny width.
- Edit Group, Change Icon, and the AutoFill exclusion toggle have the same eligibility (not read-only, not the recycle bin, not inside it), spelled as `canEditGroup`, `canChangeGroupIcon`, and `canChangeAutoFillExclusion`. Change them together. The excluded badge is hidden inside the recycle bin so a row never shows a badge it cannot act on.
- A read-only database shows `ReadOnlyIndicator` in the toolbar at every level, the root included, and no notice in the list.
- The recycle bin is never drawn as a group row at any level; it opens only from its tile, or from the root's More menu while its tile is hidden.
- iOS Recycle Bin rows name where an item came from and when it was deleted (`DatabaseViewModel.recycleBinOrigin`), only for items lying directly in the bin: inside a recycled group `LocationChanged` dates the last move, not the deletion.
- Every tile the user hides (More → Show Tiles) gets an open button in the root's More menu, because it may be the only way to reach that list.
- A cloud database's root uses the same title as a local one, never one pinned above the list. On iPhone and iPad the root's first row shows the sync state in words (`CloudSyncStatusRow`) while it syncs or has something to say. The row shortens only the skipped-check notice; failures keep their full wording, and its popover and VoiceOver value always carry the full text.
- From iOS 26 compact screens put search and New in a bottom bar; iPad and earlier releases keep New in the top bar. The identifier `entry-list.add-entry` stays on New in both places.
- `ToolbarItemPlacement.databaseActions` pins the trailing items where the SDK allows, or an iOS 27 build folds Lock into an overflow menu behind a long inline title.
- `GroupListView.entryRow(for:)` keeps its row-kind branch (verification code, selection, navigation) inside a concrete row container so `List` builds only the rows it shows. Wrapped in a `Group`, every entry of the group or view is constructed up front.
- On iPhone and iPad a group's entries stay plain `EntryRow`s, codes or not, and Copy Verification Code is in the long-press menu; only the Verification Codes view uses `VerificationCodeRow`. The Mac entry list shows codes on group rows too.
- `VerificationCodeRow` is two sibling buttons; the opening one keeps `entry.navlink` and does what the link would in each shell (select in the regular workspace, append to `workspace.navigationPath` in compact).
- The group editor never previews a custom icon: the payload carries only a standard `iconID`, and the draft leaves a custom icon alone unless a different standard one is picked.
- The group editor's tag row mirrors the entry editor's, with one intended difference: suggestions do not exclude inherited tags, because restating an ancestor's tag on a child group is legitimate.
- On Mac, `MacGroupEditorView`'s nested parent picker changes only the form; Save stages fields and parent together, with self/descendant/bin destinations refused by `DatabaseViewModel`. Groups offer standard icons only. Cancel stages nothing.

## Tests

- New-entry detail after save: `EntryCreateFocusUITests` on iPhone and iPad, `MacSmokeUITests.testNewEntryIsSelectedAfterSaving` on Mac.
- The Mac picker's disabled current group and double-click are in `MacSmokeUITests.testDraggingAnEntryOntoASidebarGroupMovesIt`.
- The sync warning and its Sync Now, pull to refresh, and the status popover, on iPhone and iPad: `CloudUnlockSmokeUITests`.
- `KeeForgeUITestCase.selectDatabaseView` is the supported way to open a collection, or return to the root, in a test.
- Row laziness: `testBrowseListsDoNotResolveOffscreenRows` in `DatabaseViewModelTests` (iOS only).

## See also

- `../AGENTS.md`, `../Entry/AGENTS.md` (shared row actions and `PendingRowActions`), `../SearchAndTags/AGENTS.md`
- `../../App/AGENTS.md`: the macOS workspace
