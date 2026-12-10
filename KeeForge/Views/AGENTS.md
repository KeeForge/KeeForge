# Views

**Scope:** SwiftUI screens for compact iPhone and regular-width iPad, and the SwiftUI content the macOS app hosts inside its AppKit windows (detail column, inline editor, history, locked pages, Settings tabs, quick search, some sheet forms). `KeeForgeMac` compiles this whole folder; Mac-only views live in `*/Mac/` or carry a `Mac` prefix and are wrapped in `#if os(macOS)`. The Mac window chrome, sidebar, entry list and toolbar are AppKit (`../../KeeForgeMac/AGENTS.md`). This file holds the rules every subfolder shares; each subfolder's `AGENTS.md` adds only what is specific to it.

## Ownership

Views compose state, collect input, and forward intent and lifecycle events. Workflow policy (unlock/lock, draft/save/conflict, editor completion, settings effects, routing) is owned in `../ViewModels/AGENTS.md`; never repeat it in a view. When a view starts needing real async or state logic, move it to `../ViewModels` or a helper type.

- Preview iOS UI work with `scripts/render-views.sh` before building, installing, or driving a simulator: add or update the screen's states in `KeeForgeTests/ViewRenderTests`, render every shipped language, and review the PNGs. Fall back to a simulator or device only for what a render cannot show, such as navigation, keyboard and focus, animation, glass effects, and secure-field contents.
- All three shells are first-class. A change to navigation, chrome, editing, or status UI has to be checked in each. iPhone and iPad share their rows, detail and editor; the Mac has its own detail, editor and AppKit lists, so a change there usually needs its Mac counterpart too.
- Compact pushes one session from the database list. iPad keeps the list visible and renders the session in a detail workspace. macOS never mounts `AppRootView` (iOS only) and has no compact/regular switch.
- macOS never mounts `Group/GroupListView.swift` or the compact stack: it browses through the AppKit sidebar and entry list (`../../KeeForgeMac/App/MacSidebarViewController.swift`, `MacEntryListViewController.swift`) and the detail column root in `../App/MacWorkspaceColumns.swift`, composed by `MacWorkspaceSplitViewController` and hosted through `MacDatabaseWorkspaceView`. Anything wired only into `GroupListView` is invisible on macOS and needs a counterpart there.
- Rows take their order from the session's `sortedEntries`/`sortedGroups` and an entry's custom icon from `customIcon(for:)`, both cached per session, rather than sorting or decoding image data in `body`.
- A shared view with no Mac caller left is wrapped in `#if os(iOS)` instead of keeping a dead Mac branch; prove it unused with a Mac build first.
- `EntryEditView` and `GroupEditView` are iOS only and carry no `NavigationStack`; their presenter supplies one. Mac group editing uses the window-owned AppKit shell hosting `MacGroupEditorView`. The Mac entry editor is `Entry/Mac/MacEntryEditorView`, inline in the detail column.
- On iOS a vault editor is the workspace's (`workspace.present(_:)`), never a list's or detail's own `@State`: a layout switch (iPhone Duo open/close, iPad resize) rebuilds every view and would drop the draft. The host passes the editor `workspace.editorCoordinator(database:)` for the same reason: a view-owned coordinator forgets a staged creation and a save in flight.

## Invariants

### macOS forms and controls

- New Mac column forms may use `.columns` inside an explicit `ScrollView` with a fixed footer. Other `Form` content shown in a macOS sheet takes `.macGroupedForm()`. The default `.columns` style does not scroll, so a form taller than its sheet clips rows where no click can reach them. Find the current ones with `grep -rl macGroupedForm KeeForge AutoFillExtension`.
- In a grouped form, text fields take `.macFormFieldStyle()` (grouped draws them borderless), and `.macLabelsHidden()` wherever a caption or section header already names the field (macOS otherwise reserves a second label column).
- A `Button` whose label fills a row takes `.macPlainRowButton()`, or macOS draws a bordered slab inside the section card.
- Icon-only controls carry an `accessibilityLabel` and `.macHelp(...)` with the same text. Not `.help()`: on iOS that becomes the VoiceOver hint and changes what a labelled control reads out.
- Inside a button or link label use `Color.primary`, not `.primary`/`.secondary`: the hierarchical styles resolve against the tint there.

All of these shims live in `../Extensions/PlatformCompat.swift`.

### Presentation hosts

- Attach `sheet`, `alert`, `confirmationDialog`, and `navigationDestination` hosts to the body's outer container, never inside an `if let` or empty-state branch. An update that flips the branch (deleting the last row, a permanent delete from a pushed editor) tears the host down and strands what it presented.
- Two sibling `.alert(item:)` on one presentation context collide and SwiftUI silently drops one. A list rendered inline in a container that already hosts a `PendingDeletion` raises its confirmation through `onRequestDeletion` (`ListScopedDeletionAlert` in `Entry/PendingRowActions.swift`); the macOS workspace asks with a native `NSAlert` (`MacWorkspaceAlerts`).
- A deleted entry's `EntryDetailView` closes itself; nothing else clears `selectedEntryID` for a permanent delete. Clearing it in the deleting update unmounts the detail column under a pushed editor, which then cannot pop. Mechanics in `Entry/AGENTS.md`.
- Both editors dismiss everything they present when a lock request arrives, because anything above the editor swallows the Save and Lock prompt. A new sheet, dialog, or importer on an editor joins that reset (the `pendingEditorLockRequest` `onChange` in each editor).
- A `confirmationDialog` goes on the control that raised it, not the form or list, so iPad anchors the popover there. Exception: a row that can scroll away or be filtered out must not host one.
- Present one thing at a time: a presentation started while an alert or swipe cell is still dismissing is dropped silently (see the deferrals in `DatabaseList/DatabaseListView.swift`). One view takes one `.fileImporter`; a second does not present reliably.

### Lists and rows

- A `ForEach` with `.onMove` produces one concrete row type. An `if`/`else` in its body gives the list two types to reconcile and a drag reorder repaints the old order; move the branch into a `ViewModifier` (`DatabaseRowChrome`).
- A `List` row holds at most one `NavigationLink`. With several, the row owns the link and a tap opens the wrong destination; a `Button` nested in a link's label gets no taps. Use sibling `Button`s that select or append to `workspace.navigationPath` (tag chips, `VerificationCodeRow`).
- Entry rows render `DatabaseViewModel.entry(withID:)`, not the entry they were handed. `KPEntry` compares equal by ID, so a caller's array looks unchanged after an edit and the row would show the pre-edit entry.

### Design

- iPhone and iPad follow the KeeForge iOS design; the Mac keeps its own look. Colors, spacing, radii, sizes and the Dynamic Type mapping come from `Components/Theme.swift` (colors in `Resources/Theme.xcassets`), never literals in a view.
- A view macOS shares branches on `PlatformDesign.followsIOSDesign` (in `../Extensions/PlatformCompat.swift`), and state colors there come from `Theme.State`, which keeps the Mac's system colors.
- Status is said in words; a color or dot only repeats it.
- `docs/design-system/` writes the iOS design down (tokens, rules, components) for new screens; its Mac section says how the Mac applies it. Update it in the same change when `Theme.swift`, `Theme.xcassets` or a component it describes changes.

### Secrets on screen

- Every reveal and authenticated copy goes through `EntrySecretAction` and the session's `secretAccess` gate. Controls invalidate it on disappearance and when their source value or session key changes.
- No `.textSelection(.enabled)` on a revealed secret: the system copy path bypasses `ClipboardService` (no expiry, no concealed type, no clear on lock). `CopyButton` is the only copy path.
- Displayed and copied field values pass through `DatabaseViewModel.resolvingFieldReferences(_:)` so `{REF:...}` shows as its target. Editors seed from the raw entry so a save keeps the reference.
- An entry row's strength meter comes only from `DatabaseViewModel.listPasswordStrength(for:)`: nil unless Show Password Strength is on (off by default, fanned out to every session like the sort order), and nil for a password holding a field reference; a row that shows its live verification code (Verification Codes, and a Mac group's code rows) shows the code instead. Rows show the level alone, never the password or its bits; the session caches only that level per entry under `contentRevision` and clears it on lock; `DatabaseViewModelTests`, `ListDisplayCachesTests` and `MacEntryListViewControllerTests` cover it.
- A reference that reaches a password or protected field never resolves on an ungated path: list rows show the concealed mask, the detail and history views show the field as a `ProtectedFieldRow` (`ReferenceAwareFieldRow`), and copies take the device-owner gate. Only gated reveal and copy use `resolvingFieldReferencesIncludingProtectedValues(_:)`.
- A User Name, URL or Notes the entry marks protected (`ProtectedStandardField`) is gated the same way: pass `isStoredProtected` to `ReferenceAwareFieldRow`, and read list text through `resolvingFieldReferences(of:in:)`. Inside a section whose header already names the field (Notes), pass `showsLabel: false` so the concealed row does not repeat it. On Mac, a concealed Username, Website or Notes row has the gated copy button. Title is never concealed: it names the entry everywhere.

### Accessibility identifiers

- `KeeForgeUITests` and `KeeForgeMacUITests` share one identifier surface. Keep identifiers stable or update both suites in the same change, including identifiers no test references yet. A new flow adds identifiers with the feature instead of leaving tests to match visible labels.
- Identifier stability is not element-type stability. macOS group rows are `NSOutlineView` cells and entry rows `NSTableView` cells, with the identifier on the row's title text, so `group.navlink` / `entry.navlink` are not buttons there: Mac tests query with `descendants(matching: .any)` (`MacUITestCase.rowQuery`), never `app.buttons`.
- An identifier on a container replaces the identifiers of the controls inside it. Put it on a leaf, or declare the container `.accessibilityElement(children: .contain)` (the tag strips do). This is why the tip cards and the quick-search root carry none.
- iOS 27 drops identifiers from buttons inside a `Section` of a SwiftUI `Menu` (labels survive). Tests reach those items with `KeeForgeUITestCase.menuButton(identifier:label:)`; keep both the identifier and a stable label.
- Expose a count or state a test reads as the element's accessibility value, not inside a locale-formatted label.

## Tests

- View behavior belongs in view-model unit tests where possible. For navigation, split-view, or sheet changes run the smallest affected class from `../../KeeForgeUITests/AGENTS.md`.
- macOS: follow "macOS tests" in `../../AGENTS.md`. Selection and keyboard behavior of the Mac lists: `MacListKeyboardNavigationUITests`.

## See also

- `../ViewModels/AGENTS.md`: workflow owners the views forward to
- `../App/AGENTS.md`: the shells and the macOS workspace
- `../Extensions/AGENTS.md`: `PlatformCompat` shims
- `../../KeeForgeUITests/AGENTS.md`, `../../KeeForgeMacUITests/AGENTS.md`

- A committed or indeterminate local-save warning ends the requested operation with acknowledgement. Do not leave the same rekey/settings Save action enabled or run successful-completion haptics. Recovery export and destructive discard are separate actions; export failure never authorizes deletion.
