#if os(macOS)
import SwiftUI

/// The window's `MacWorkspaceToolbar` owns the toolbar and search field while
/// this is shown; the root host stops bridging SwiftUI toolbars for it. The
/// split runs under the titlebar so each column takes its top inset from its
/// own safe area.
struct MacDatabaseWorkspaceView: View {
    let viewModel: DatabaseViewModel
    let presentation: MacWorkspacePresentation
    @Environment(MacWindowWorkspace.self) private var workspace
    @State private var exportRequest: DatabaseExportRequest?

    var body: some View {
        MacWorkspacePresentationHost(viewModel: viewModel, presentation: presentation) {
            Group {
                if let controller = workspace.splitViewController, controller.session === viewModel {
                    MacWorkspaceSplitView(controller: controller)
                        .id(ObjectIdentifier(controller))
                        .ignoresSafeArea(.container, edges: .top)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .cloudKeyCheckPrompts(viewModel.cloudKeyCheck,
                              exportCopy: { exportRequest = .currentCopy(viewModel.databaseReference) },
                              changeKeyAgain: { MacWorkspaceCommands(session: viewModel, presentation: presentation).changeMasterKey() },
                              onSettled: { presentation.pendingUploads.reload() })
        .databaseExporter(request: $exportRequest)
    }
}
#endif
