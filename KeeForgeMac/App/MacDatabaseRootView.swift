import SwiftUI

/// What the locked pages ask their window for.
struct MacLockedWindowActions {
    /// Escape on the unlock form: closes the window and shows the Databases window.
    var close: @MainActor () -> Void = {}
    var reconnect: @MainActor () -> Void = {}
    var reconnectForKeyCheck: @MainActor () -> Void = {}
    var removeFromList: @MainActor () -> Void = {}
}

/// The stable root of one database window: that session's unlock, opening,
/// recovery and unlocked content, its automatic unlock, and the enrollment
/// and passkey import sheets bound to this database. Mounted for the
/// controller's whole life, so a lock or unlock never drops a sheet.
struct MacDatabaseRootView: View {
    @Bindable var session: DatabaseViewModel
    let enrollment: TOTPEnrollmentCoordinator
    let passkeyImport: PasskeyImportCoordinator
    let unlockForm: MacUnlockFormModel
    let actions: MacLockedWindowActions
    @Environment(MacWorkspacePresentation.self) private var presentation

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeInOut(duration: 0.25), value: session.state)
            // Above the state switch: mounting counts as opening and may prompt.
            .background { MacBiometricAutoUnlockObserver(viewModel: session) }
            .modifier(MacIncomingPresentation(session: session, enrollment: enrollment, passkeyImport: passkeyImport))
    }

    @ViewBuilder private var content: some View {
        if let page = MacDatabaseOpenPage.make(for: session) {
            lockedPage(page)
                .transition(.opacity)
        } else {
            MacDatabaseWorkspaceView(viewModel: session, presentation: presentation)
                .transition(.opacity)
        }
    }

    @ViewBuilder private func lockedPage(_ page: MacDatabaseOpenPage) -> some View {
        let summary = MacLockedDatabaseSummary(reference: session.databaseReference,
            lastOpened: DatabaseListViewModel.lastOpenedDescription(for: session.databaseReference))
        switch page {
        case .form(let card, let footer):
            MacUnlockView(session: session, form: unlockForm, summary: summary, card: card, footer: footer,
                          onClose: actions.close)
        case .opening(let opening):
            MacDatabaseOpeningView(summary: summary, opening: opening, onCancel: { _ = session.cancelUnlockAttempt() })
        case .recovery(let recovery):
            MacDatabaseRecoveryView(session: session, form: unlockForm, page: recovery,
                                    onReconnect: actions.reconnect, onRemoveFromList: actions.removeFromList)
        case .unavailable:
            MacDatabaseUnavailableView(summary: summary)
        case .keyCheck:
            CloudKeyCheckScreen(session: session, reconnect: actions.reconnectForKeyCheck,
                                onSettled: { presentation.pendingUploads.reload() })
        }
    }
}

/// Presents a verification-code enrollment, or another app's passkey export,
/// only in the window of the database it was bound to; focus changes never
/// retarget either. One sheet modifier serves both, so a new request replaces
/// the sheet on screen instead of being dropped while that one closes.
private struct MacIncomingPresentation: ViewModifier {
    private enum Sheet: Identifiable {
        case enrollment(PendingTOTPEnrollment)
        case passkeyImport(PendingPasskeyImport)

        var id: UUID {
            switch self {
            case .enrollment(let pending): pending.id
            case .passkeyImport(let pending): pending.id
            }
        }
    }

    let session: DatabaseViewModel
    @Bindable var enrollment: TOTPEnrollmentCoordinator
    @Bindable var passkeyImport: PasskeyImportCoordinator

    private var routingSession: TOTPEnrollmentCoordinator.Session {
        MacWindowCoordinator.enrollmentSession(for: session)
    }

    private var isEnrollmentDestination: Bool {
        enrollment.destinationDatabaseID == session.databaseReference.id
    }

    private var isImportDestination: Bool {
        passkeyImport.destinationDatabaseID == session.databaseReference.id
    }

    private var presentedEnrollmentID: UUID? {
        isEnrollmentDestination ? enrollment.presentedEnrollment?.id : nil
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: presentedSheet) { sheet in
                switch sheet {
                case .enrollment(let pending):
                    enrollmentSheet(pending)
                case .passkeyImport(let pending):
                    passkeyImportSheet(pending)
                }
            }
            .onChange(of: routingSession, initial: true) { _, newSession in
                if isEnrollmentDestination {
                    enrollment.updateSession(newSession)
                }
                // An import not bound yet goes to the first window that unlocks.
                if isImportDestination || passkeyImport.destinationDatabaseID == nil {
                    passkeyImport.updateSession(newSession)
                }
            }
            .onChange(of: presentedEnrollmentID) { _, enrollmentID in
                // An enrollment replaces the import screen, which cannot read the export again.
                guard enrollmentID != nil, isImportDestination, let importID = passkeyImport.presentedImport?.id else { return }
                passkeyImport.finishImport(id: importID)
            }
            .incomingAlerts(enrollment: alert, passkeyImport: passkeyImportAlert)
    }

    @ViewBuilder
    private func enrollmentSheet(_ pending: PendingTOTPEnrollment) -> some View {
        if enrollment.canApplyEnrollment(id: pending.id, session: routingSession) {
            TOTPEnrollmentDestinationView(
                databaseViewModel: session, uri: pending.uri,
                onFinished: { enrollment.cancelEnrollment(id: pending.id, session: routingSession) },
                onEditorOpened: { enrollment.handOffToEditor(id: pending.id, session: routingSession) },
                onEditorFinished: {
                    enrollment.editorFinished(id: pending.id, completion: $0, session: routingSession)
                }
            )
            .onAppear { enrollment.enrollmentDidAppear(id: pending.id, session: routingSession) }
            .id("\(pending.id)-\(session.lockCycleID)")
            .macSheetFrame()
        }
    }

    @ViewBuilder
    private func passkeyImportSheet(_ pending: PendingPasskeyImport) -> some View {
        if passkeyImport.canShowImport(id: pending.id, session: routingSession) {
            CredentialImportView(session: session, token: pending.token) {
                passkeyImport.finishImport(id: pending.id)
            }
            .onAppear { passkeyImport.importDidAppear(id: pending.id, session: routingSession) }
            .id(pending.id)
        }
    }

    private var presentedSheet: Binding<Sheet?> {
        Binding(
            get: {
                if isEnrollmentDestination, let pending = enrollment.presentedEnrollment {
                    return .enrollment(pending)
                }
                guard isImportDestination, let pending = passkeyImport.presentedImport else { return nil }
                return .passkeyImport(pending)
            },
            set: { newValue in
                guard newValue == nil else { return }
                if isEnrollmentDestination, let id = enrollment.presentedEnrollment?.id {
                    enrollment.cancelEnrollment(id: id, session: routingSession)
                } else if isImportDestination, let id = passkeyImport.presentedImport?.id {
                    passkeyImport.finishImport(id: id)
                }
            }
        )
    }

    private var alert: Binding<TOTPEnrollmentAlert?> {
        Binding(
            get: { isEnrollmentDestination ? enrollment.enrollmentAlert : nil },
            set: { if $0 == nil, isEnrollmentDestination { enrollment.enrollmentAlert = nil } }
        )
    }

    private var passkeyImportAlert: Binding<PasskeyImportAlert?> {
        Binding(
            get: { isImportDestination ? passkeyImport.alert : nil },
            set: { if $0 == nil, isImportDestination { passkeyImport.alert = nil } }
        )
    }
}
