import SwiftUI

#if !os(macOS)
struct SaveConflictAlertModifier: ViewModifier {
    @Bindable var viewModel: DatabaseViewModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var isPresented = false
    @State private var showsLocalRecovery = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: PendingLocalSaveStore.didChange)) { _ in
                Task { await viewModel.refreshLocalConflictRecovery() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await viewModel.refreshLocalConflictRecovery() } }
            }
            .onChange(of: viewModel.saveConflict) { _, newValue in
                if newValue != nil {
                    isPresented = true
                }
            }
            .alert("Save Conflict", isPresented: $isPresented) {
                if viewModel.saveConflict?.requiresLocalRecovery == true {
                    Button("Database Details") { showsLocalRecovery = true }
                        .accessibilityIdentifier("save-conflict.recovery")
                } else {
                    Button("Merge Changes") {
                        Task {
                            do {
                                try await viewModel.mergeAndSave()
                            } catch {
                                viewModel.presentSaveError(error)
                            }
                        }
                    }
                    .accessibilityIdentifier("save-conflict.merge")

                    Button("Reload and Re-edit") {
                        Task {
                            do {
                                try await viewModel.reloadDiscardingDraft()
                            } catch {
                                viewModel.presentSaveError(error)
                            }
                        }
                    }
                    .accessibilityIdentifier("save-conflict.reload")

                    Button("Save as Conflict Copy") {
                        Task {
                            do {
                                try await viewModel.saveAsConflictCopy()
                            } catch {
                                viewModel.presentSaveError(error)
                            }
                        }
                    }
                    .accessibilityIdentifier("save-conflict.save-as-copy")

                }

                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("save-conflict.cancel")
            } message: {
                if viewModel.saveConflict?.requiresLocalRecovery == true {
                    Text("Local recovery is still pending. Keep your draft and open Database Details to export unsaved changes and review recovery actions.")
                } else {
                    Text("The database changed outside KeeForge. Merge both sets of changes, reload it, or save your draft as a sibling conflict copy.")
                        + Text(verbatim: viewModel.saveConflictHardwareKeyPrompt.map { "\n\n" + $0 } ?? "")
                }
            }
            .alert(
                "Changes Merged",
                isPresented: Binding(
                    get: { viewModel.mergeSummaryMessage != nil },
                    set: { _ in }
                )
            ) {
                Button("OK") {
                    viewModel.acknowledgeMergeSummary()
                }
                .accessibilityIdentifier("merge-summary.ok")
            } message: {
                Text(viewModel.mergeSummaryMessage ?? "")
            }
            // A declined merge is not a dead end: acknowledging it puts the
            // conflict alert back up, with the same Reload and Save-as-Copy
            // options the user started from.
            .alert(
                "Couldn't Merge Changes",
                isPresented: Binding(
                    get: { viewModel.mergeFailure != nil },
                    set: { _ in }
                )
            ) {
                Button("OK") {
                    viewModel.dismissMergeFailure()
                    if viewModel.saveConflict != nil {
                        isPresented = true
                    }
                }
                .accessibilityIdentifier("merge-failure.ok")
            } message: {
                Text(viewModel.mergeFailure?.message ?? "")
            }
            // `PendingUploadConflictBanner` starts this merge; its result
            // reuses the "Changes Merged" alert above. Recovery found while opening is not a merge.
            .alert(
                viewModel.pendingUploadMergeFailure == .localSourceRecovery ? "Local Save Recovery" : "Couldn't Merge Changes",
                isPresented: Binding(
                    get: { viewModel.pendingUploadMergeFailure != nil },
                    set: { _ in }
                )
            ) {
                if viewModel.pendingUploadMergeFailure?.offersLocalRecovery == true {
                    Button("Database Details") {
                        viewModel.dismissPendingUploadMergeFailure()
                        showsLocalRecovery = true
                    }
                    .accessibilityIdentifier("pending-local.recover")
                }
                Button("OK") {
                    viewModel.dismissPendingUploadMergeFailure()
                }
                .accessibilityIdentifier("pending-upload-merge.failure-ok")
            } message: {
                Text(viewModel.pendingUploadMergeFailure?.message ?? "")
            }
            .sheet(isPresented: $showsLocalRecovery) {
                DatabaseDetailsView(reference: viewModel.databaseReference, sessionViewModel: viewModel)
                    .macSheetFrame()
            }
    }
}

#endif

extension View {
    /// On macOS the open workspace's `MacWorkspaceAlerts` presents these natively.
    @ViewBuilder
    func saveConflictAlert(viewModel: DatabaseViewModel) -> some View {
        #if os(macOS)
        self
        #else
        modifier(SaveConflictAlertModifier(viewModel: viewModel))
        #endif
    }
}
