#if os(iOS)
import SwiftUI

// Selection mode for the entry lists: the context-menu item that starts it, the
// row it turns an entry into, and the bar that ends it, or deletes or moves
// what was picked. Shared for the reason the other row actions are: the three shells
// must not drift in wording, gating, or identifiers. The selection itself
// lives in `DatabaseWorkspaceState.entrySelection`.

/// The Select Entries item every entry row's context menu offers, after Move
/// to Group. It starts selection mode with this entry picked, behind Move to
/// Group's gate: moving is what a selection is for.
struct EntryRowSelectAction: View {
    let entryID: UUID
    let viewModel: DatabaseViewModel

    var body: some View {
        let actions = EntryRowActions(entryID: entryID, session: viewModel)
        if actions.canSelect {
            Button("Select Entries", systemImage: "checklist") {
                actions.beginSelection()
            }
            .accessibilityIdentifier(EntryRowActions.selectIdentifier)
        }
    }
}

struct EntrySelectionIndicator: View {
    let isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .accessibilityHidden(true)
    }
}

/// An entry row while its list is in selection mode: a tap picks the entry
/// instead of opening it, and the row offers no other action. An entry that
/// cannot be moved stays visible but takes no taps.
struct EntrySelectionRow<Row: View>: View {
    let entryID: UUID
    let viewModel: DatabaseViewModel
    /// The identifier the row carries outside selection mode.
    let identifier: String
    @ViewBuilder let row: Row

    var body: some View {
        let isSelectable = EntryRowActions(entryID: entryID, session: viewModel).canSelect
        let isSelected = viewModel.workspace.entrySelection?.contains(entryID) == true
        Button {
            viewModel.workspace.toggleEntrySelection(entryID)
        } label: {
            HStack(spacing: 12) {
                EntrySelectionIndicator(isSelected: isSelected)
                    .opacity(isSelectable ? 1 : 0)
                row
            }
        }
        .buttonStyle(.plain)
        .disabled(isSelectable == false)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

/// What a list shows along its bottom edge in selection mode: how many entries
/// are picked, the way out, Delete, and Move to Group. It hands the move back
/// rather than presenting the picker, because each shell hosts that sheet itself.
struct EntrySelectionBar: View {
    let viewModel: DatabaseViewModel
    let onMove: (PendingMove) -> Void
    @State private var pendingRecycle: Set<UUID>?

    var body: some View {
        VStack(spacing: 0) {
            if let selection = viewModel.workspace.entrySelection {
                Divider()
                // Narrow columns, long translations and large text leave the
                // count, then the three buttons, no room in one row.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        cancelButton
                        Spacer(minLength: 8)
                        countLabel(for: selection)
                        Spacer(minLength: 8)
                        deleteButton(for: selection)
                        moveButton(for: selection)
                    }
                    VStack(spacing: 6) {
                        countLabel(for: selection)
                        HStack(spacing: 12) {
                            cancelButton
                            Spacer(minLength: 8)
                            deleteButton(for: selection)
                            moveButton(for: selection)
                        }
                    }
                    VStack(spacing: 6) {
                        HStack {
                            cancelButton
                            Spacer(minLength: 8)
                            countLabel(for: selection)
                        }
                        HStack {
                            deleteButton(for: selection)
                            Spacer(minLength: 8)
                            moveButton(for: selection)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .background(.bar)
        .modifier(EntrySelectionRecycleAlert(pending: $pendingRecycle, viewModel: viewModel))
    }

    private var cancelButton: some View {
        Button("Cancel") {
            viewModel.workspace.endEntrySelection()
        }
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("entry-selection.cancel")
    }

    private func countLabel(for selection: Set<UUID>) -> some View {
        Text(selection.isEmpty ? String(localized: "Select Entries") : String(localized: "\(selection.count) entries"))
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .accessibilityIdentifier("entry-selection.count")
    }

    private func deleteButton(for selection: Set<UUID>) -> some View {
        Button("Delete", role: .destructive) {
            pendingRecycle = selection
        }
        .tint(.red)
        .disabled(selection.isEmpty || viewModel.isReadOnly)
        .accessibilityIdentifier("entry-selection.delete")
    }

    private func moveButton(for selection: Set<UUID>) -> some View {
        Button("Move to Group") {
            onMove(.entries(selection))
        }
        .fontWeight(.semibold)
        .disabled(selection.isEmpty || viewModel.isReadOnly)
        .accessibilityIdentifier("entry-selection.move")
    }
}

extension View {
    /// Hosts the selection bar on a screen that lists entries.
    func entrySelectionBar(viewModel: DatabaseViewModel, onMove: @escaping (PendingMove) -> Void) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            EntrySelectionBar(viewModel: viewModel, onMove: onMove)
        }
    }
}

/// Selection mode's controls: in the navigation and bottom bars on iPhone,
/// laid out like Notes (Select All and Done at the top, Move to Group at the
/// bottom, the count as the title); the bottom-edge bar elsewhere.
struct EntrySelectionChrome: ViewModifier {
    let viewModel: DatabaseViewModel
    let usesToolbar: Bool
    let selectableEntryIDs: [UUID]
    let onMove: (PendingMove) -> Void
    @State private var pendingRecycle: Set<UUID>?

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), usesToolbar {
            if let selection = viewModel.workspace.entrySelection {
                content
                    .navigationBarBackButtonHidden(true)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            selectAllButton(selection: selection)
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                viewModel.workspace.endEntrySelection()
                            } label: {
                                Image(systemName: "checkmark")
                            }
                            .buttonStyle(.glassProminent)
                            .accessibilityLabel("Done")
                            .accessibilityIdentifier("entry-selection.cancel")
                        }
                        ToolbarItem(placement: .bottomBar) {
                            Button {
                                onMove(.entries(selection))
                            } label: {
                                Image(systemName: "folder")
                            }
                            .disabled(selection.isEmpty || viewModel.isReadOnly)
                            .accessibilityLabel("Move to Group")
                            .accessibilityIdentifier("entry-selection.move")
                        }
                        ToolbarSpacer(.flexible, placement: .bottomBar)
                        ToolbarItem(placement: .bottomBar) {
                            Button(role: .destructive) {
                                pendingRecycle = selection
                            } label: {
                                Image(systemName: "trash")
                            }
                            .disabled(selection.isEmpty || viewModel.isReadOnly)
                            .accessibilityLabel("Delete")
                            .accessibilityIdentifier("entry-selection.delete")
                        }
                    }
                    .modifier(EntrySelectionRecycleAlert(pending: $pendingRecycle, viewModel: viewModel))
            } else {
                content
            }
        } else {
            content.entrySelectionBar(viewModel: viewModel, onMove: onMove)
        }
    }

    @ViewBuilder
    private func selectAllButton(selection: Set<UUID>) -> some View {
        let allSelected = selectableEntryIDs.isEmpty == false
            && Set(selectableEntryIDs).isSubset(of: selection)
        if selectableEntryIDs.isEmpty == false {
            Button(allSelected ? "Deselect All" : "Select All") {
                if allSelected {
                    viewModel.workspace.deselectEntries(selectableEntryIDs)
                } else {
                    viewModel.workspace.selectEntries(selectableEntryIDs)
                }
            }
            .accessibilityIdentifier("entry-selection.select-all")
        }
    }
}

/// Asks before the picked entries go to the Recycle Bin, then saves them once.
private struct EntrySelectionRecycleAlert: ViewModifier {
    @Binding var pending: Set<UUID>?
    let viewModel: DatabaseViewModel

    func body(content: Content) -> some View {
        content.alert(
            recycleTitle,
            isPresented: Binding(
                get: { pending != nil },
                set: { if $0 == false { pending = nil } }
            ),
            presenting: pending
        ) { entryIDs in
            Button("Delete", role: .destructive) {
                recycle(entryIDs)
            }
            Button("Cancel", role: .cancel) {}
        } message: { entryIDs in
            if entryIDs.count == 1 {
                Text("The entry will be moved to the Recycle Bin.")
            } else {
                Text("The selected entries will be moved to the Recycle Bin.")
            }
        }
    }

    private var recycleTitle: String {
        String(localized: "Delete \(pending?.count ?? 0) Entries?")
    }

    private func recycle(_ entryIDs: Set<UUID>) {
        do {
            try viewModel.recycleEntries(entryIDs: entryIDs)
            viewModel.workspace.endEntrySelection()
            Task { await viewModel.saveHandlingError() }
        } catch {
            viewModel.presentSaveError(error)
        }
    }
}

/// Hosts a list's own selection bar, and nothing when the list renders inline
/// inside a screen that already shows one — the split `ListScopedDeletionAlert`
/// makes for the delete confirmation, so one screen never stacks two bars.
struct ListScopedSelectionBar: ViewModifier {
    let viewModel: DatabaseViewModel
    let isHosted: Bool
    let onMove: (PendingMove) -> Void

    func body(content: Content) -> some View {
        if isHosted {
            content.entrySelectionBar(viewModel: viewModel, onMove: onMove)
        } else {
            content
        }
    }
}
#endif
