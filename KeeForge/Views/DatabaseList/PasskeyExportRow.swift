#if os(iOS)
import AuthenticationServices
import SwiftUI

/// Database Details' Export Passkeys…: a confirmation, then the system's
/// credential exchange, where the user picks the app that receives them.
struct PasskeyExportRow: View {
    @State private var model: PasskeyExportViewModel
    @State private var isConfirming = false

    private enum ExportAlert {
        case confirmation
        case result(PasskeyExportViewModel.Result)
    }

    init(session: DatabaseViewModel) {
        _model = State(initialValue: PasskeyExportViewModel(session: session))
    }

    var body: some View {
        Button {
            isConfirming = true
        } label: {
            HStack {
                Label("Export Passkeys…", systemImage: "person.badge.key")
                if model.isExporting {
                    Spacer()
                    ProgressView()
                }
            }
        }
        .disabled(model.canExport == false)
        .accessibilityIdentifier("database-details.export-passkeys")
        // One alert for both steps: sibling alerts on one view collide.
        .alert(alertTitle, isPresented: isAlertPresented, presenting: currentAlert) { alert in
            switch alert {
            case .confirmation:
                Button(model.confirmationButtonTitle) {
                    // The system sheet or the result alert would be dropped
                    // while this alert is still dismissing.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(500))
                        await model.export(from: Self.presentationAnchor())
                    }
                }
                .accessibilityIdentifier("passkey-export.confirm")
                Button("Cancel", role: .cancel) {}
            case .result:
                Button("OK") {}
            }
        } message: { alert in
            switch alert {
            case .confirmation: Text(model.confirmationMessage)
            case .result(let result): Text(result.message)
            }
        }
    }

    private var currentAlert: ExportAlert? {
        if isConfirming { return .confirmation }
        return model.result.map(ExportAlert.result)
    }

    private var alertTitle: String {
        switch currentAlert {
        case .confirmation, nil: model.confirmationTitle
        case .result(let result): result.title
        }
    }

    private var isAlertPresented: Binding<Bool> {
        Binding(
            get: { currentAlert != nil },
            set: { isPresented in
                guard isPresented == false else { return }
                isConfirming = false
                model.result = nil
            }
        )
    }

    private static func presentationAnchor() -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return window
        }
        return ASPresentationAnchor()
    }
}
#endif
