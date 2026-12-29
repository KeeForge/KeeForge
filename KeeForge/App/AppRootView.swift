#if os(iOS)
import AuthenticationServices
import StoreKit
import SwiftUI

struct AppRootView: View {
    @Bindable var listViewModel: DatabaseListViewModel
    let sessionStore: DatabaseSessionStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    let routing: AppRoutingCoordinator
    /// The layout on screen. It trails the size class by one update so the
    /// workspace is carried over before the other layout is built.
    @State private var appliedRegularLayout: Bool?

    var body: some View {
        @Bindable var routing = routing
        @Bindable var enrollmentCoordinator = routing.enrollment
        @Bindable var passkeyImportCoordinator = routing.passkeyImport
        Group {
            if !routing.didResolveInitialRoute {
                LaunchRoutingView()
            } else {
                rootContent
            }
        }
        .environment(\.horizontalSizeClass, usesRegularLayout ? .regular : .compact)
        .onAppear {
            appliedRegularLayout = horizontalSizeClass == .regular
        }
        .onChange(of: horizontalSizeClass) { _, newValue in
            applyLayout(regular: newValue == .regular)
        }
        .overlay(alignment: .top) {
            if Self.showsLayoutSwitchForUITests {
                Button { applyLayout(regular: !usesRegularLayout) } label: {
                    Text(verbatim: "Switch Layout").font(.caption2)
                }
                .accessibilityIdentifier("ui-testing.switch-layout")
            }
        }
        .task {
            await resolveInitialExperienceIfNeeded()
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
        .modifier(CredentialExchangeActivityHandler(receive: receivePasskeyImport))
        .sheet(item: $routing.whatsNewRelease, onDismiss: finishWhatsNewPresentation) { release in
            WhatsNewView(release: release)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        // One modifier for both, so a new request replaces the sheet on screen
        // instead of being dropped while that one dismisses.
        .sheet(item: rootSheetPresentation) { sheet in
            switch sheet {
            case .enrollment(let enrollment):
                enrollmentSheet(enrollment)
            case .passkeyImport(let pending):
                passkeyImportSheet(pending)
            }
        }
        .onChange(of: routing.enrollment.presentedEnrollment?.id) { _, enrollmentID in
            // An enrollment replaces the import screen, which cannot read the export again.
            guard enrollmentID != nil, let importID = routing.passkeyImport.presentedImport?.id else { return }
            routing.passkeyImport.finishImport(id: importID)
        }
        .onChange(of: routingSession, initial: true) { _, session in
            routing.enrollment.updateSession(session)
            routing.passkeyImport.updateSession(session)
            // Unlocking stamps the reference. Reloading only on the way back
            // races the list's rebuild, which can keep the rows it built first.
            if session?.isUnlocked == true {
                listViewModel.reload()
            }
        }
        .onChange(of: routing.databaseTransition?.id, initial: true) { _, _ in
            finishDatabaseTransitionIfReady()
        }
        .onChange(of: databaseTransitionState) { _, _ in
            finishDatabaseTransitionIfReady()
        }
        .task(id: routing.enrollment.deferredPresentation?.id) {
            guard let requestID = routing.enrollment.deferredPresentation?.id else { return }
            // SwiftUI drops presentations raised during another sheet's dismissal.
            do {
                try await Task.sleep(for: .milliseconds(450))
            } catch {
                return
            }
            routing.enrollment.completeDeferredPresentation(id: requestID)
        }
        // The import waits for an enrollment on screen to close.
        .task(id: DeferredPresentationGate(
            requestID: routing.passkeyImport.deferredPresentation?.id,
            isBlocked: routing.enrollment.presentedEnrollment != nil
        )) {
            guard let requestID = routing.passkeyImport.deferredPresentation?.id,
                  routing.enrollment.presentedEnrollment == nil else { return }
            do {
                try await Task.sleep(for: .milliseconds(450))
            } catch {
                return
            }
            routing.passkeyImport.completeDeferredPresentation(id: requestID)
        }
        .onChange(of: scenePhase) { _, _ in
            routing.enrollment.discardExpiredEnrollment()
            routing.passkeyImport.discardExpiredImport()
        }
        .incomingAlerts(enrollment: $enrollmentCoordinator.enrollmentAlert, passkeyImport: $passkeyImportCoordinator.alert)
    }

    private var routingSession: TOTPEnrollmentCoordinator.Session? {
        sessionStore.activeSession.map {
            TOTPEnrollmentCoordinator.Session(
                databaseID: $0.databaseReference.id, identity: ObjectIdentifier($0), lockCycleID: $0.lockCycleID, isUnlocked: $0.state == .unlocked
            )
        }
    }

    private var databaseTransitionState: AppRoutingCoordinator.DatabaseTransitionState? {
        sessionStore.activeSession.map(AppRoutingCoordinator.DatabaseTransitionState.init)
    }

    private var rootSheetPresentation: Binding<RootSheet?> {
        let enrollmentID = routing.enrollment.presentedEnrollment?.id
        let importID = routing.passkeyImport.presentedImport?.id
        let session = routingSession
        return Binding(
            get: {
                if let enrollment = routing.enrollment.presentedEnrollment {
                    return .enrollment(enrollment)
                }
                return routing.passkeyImport.presentedImport.map(RootSheet.passkeyImport)
            },
            set: { sheet in
                guard sheet == nil else { return }
                if let enrollmentID {
                    routing.enrollment.updateSession(routingSession)
                    routing.enrollment.cancelEnrollment(id: enrollmentID, session: session)
                } else if let importID {
                    routing.passkeyImport.finishImport(id: importID)
                }
            }
        )
    }

    @ViewBuilder
    private func enrollmentSheet(_ enrollment: PendingTOTPEnrollment) -> some View {
        // The session is re-read at presentation time; when it vanished in
        // between (locked or closed), the `onChange` on the routing session re-parks.
        if let activeSession = sessionStore.activeSession,
           let enrollmentSession = routingSession,
           routing.enrollment.canApplyEnrollment(id: enrollment.id, session: enrollmentSession) {
            TOTPEnrollmentDestinationView(
                databaseViewModel: activeSession,
                uri: enrollment.uri
            ) {
                routing.enrollment.updateSession(routingSession)
                routing.enrollment.cancelEnrollment(
                    id: enrollment.id,
                    session: enrollmentSession
                )
            }
            // The parked copy is only released once the sheet is actually
            // on screen; until then it is the retry path.
            .onAppear {
                routing.enrollment.updateSession(routingSession)
                routing.enrollment.enrollmentDidAppear(
                    id: enrollment.id,
                    session: enrollmentSession
                )
            }
            // Rebuild the content when either the enrollment or the
            // session changes under the open sheet (a second otpauth URL,
            // or a swap to another unlocked database): the content
            // snapshots its view model in @State at init and would
            // otherwise keep enrolling the old secret into the old
            // database.
            .id("\(enrollment.id)-\(enrollmentSession.identity)-\(enrollmentSession.lockCycleID)")
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func passkeyImportSheet(_ pending: PendingPasskeyImport) -> some View {
        if let activeSession = sessionStore.activeSession,
           let importSession = routingSession,
           routing.passkeyImport.canShowImport(id: pending.id, session: importSession) {
            CredentialImportView(session: activeSession, token: pending.token) {
                routing.passkeyImport.finishImport(id: pending.id)
            }
            .onAppear {
                routing.passkeyImport.importDidAppear(id: pending.id, session: importSession)
            }
            // The export can be read only once, so a session change ends the
            // screen (`updateSession`) instead of rebuilding it.
            .id(pending.id)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        if usesRegularLayout {
            if let activeSession = sessionStore.activeSession, case .unlocked = activeSession.state {
                RegularDatabaseWorkspaceView(viewModel: activeSession)
            } else {
                NavigationSplitView {
                    DatabaseListView(
                        viewModel: listViewModel,
                        onSelectDatabase: openDatabase,
                        onCreateDatabase: openCreatedDatabase,
                        selectedDatabaseID: sessionStore.activeSession?.databaseReference.id,
                        isSidebarColumn: true
                    )
                    .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 380)
                } detail: {
                    Group {
                        if let activeSession = sessionStore.activeSession {
                            RegularDatabaseScene(
                                viewModel: activeSession,
                                onReturnToList: returnToDatabaseList,
                                rememberKeyFile: listViewModel.rememberKeyFile
                            )
                        } else {
                            ContentUnavailableView(
                                "Select a Database",
                                systemImage: "externaldrive.connected.to.line.below",
                                description: Text("Choose a database from the sidebar to unlock and browse it.")
                            )
                        }
                    }
                    .appSettingsToolbarButton()
                }
                .navigationSplitViewStyle(.balanced)
            }
        } else {
            if let activeSession = sessionStore.activeSession {
                CompactDatabaseHost(
                    listViewModel: listViewModel,
                    viewModel: activeSession,
                    onSelectDatabase: openDatabase,
                    onCreateDatabase: openCreatedDatabase,
                    onReturnToList: returnToDatabaseList
                )
            } else {
                DatabaseListView(
                    viewModel: listViewModel,
                    onSelectDatabase: openDatabase,
                    onCreateDatabase: openCreatedDatabase
                )
            }
        }
    }

    private var usesRegularLayout: Bool {
        appliedRegularLayout ?? (horizontalSizeClass == .regular)
    }

    /// iPhone Duo opening or closing, or an iPad window resizing.
    private func applyLayout(regular: Bool) {
        guard regular != usesRegularLayout else { return }
        sessionStore.activeSession?.workspace.adaptNavigation(toRegularLayout: regular)
        appliedRegularLayout = regular
    }

    /// UI tests switch layouts with this control: no simulator can open or
    /// close an iPhone Duo from a test.
    private static let showsLayoutSwitchForUITests: Bool = {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-ui-testing") && arguments.contains("-ui-testing-layout-switch")
        #else
        false
        #endif
    }()

    private func resolveInitialExperienceIfNeeded() async {
        guard !routing.didResolveInitialRoute else { return }
        let mayAutoOpen = sessionStore.activeSession == nil
        if let reference = routing.resolveInitialRoute(
            hasActiveSession: sessionStore.activeSession != nil,
            release: mayAutoOpen ? WhatsNewPresentationService.releaseToPresent() : nil,
            autoOpenReference: mayAutoOpen ? listViewModel.databaseToAutoOpenOnLaunch() : nil
        ) {
            openDatabase(reference)
        }
    }

    private func openDatabase(_ reference: DatabaseReference) {
        routing.requestDatabaseTransition(to: .open(reference), from: sessionStore.activeSession)
    }

    private func finishDatabaseTransitionIfReady() {
        guard let destination = routing.completeDatabaseTransition(from: sessionStore.activeSession) else { return }
        switch destination {
        case .open(let reference):
            if let id = sessionStore.activeSessionID {
                guard sessionStore.retire(id) else { return }
            }
            let session = sessionStore.open(reference)
            sessionStore.activeSessionID = session.databaseReference.id
        case .close:
            returnToDatabaseList()
        }
        routing.enrollment.updateSession(routingSession)
        routing.passkeyImport.updateSession(routingSession)
    }

    private func openDatabaseAfterLaunchPresentation(_ reference: DatabaseReference) {
        if let reference = routing.requestDatabase(reference) {
            openDatabase(reference)
        }
    }

    private func finishWhatsNewPresentation() {
        if let reference = routing.finishLaunchPresentation() {
            openDatabase(reference)
        }
        routing.enrollment.updateSession(routingSession)
        routing.enrollment.resumeEnrollmentAfterLaunchPresentation()
        routing.passkeyImport.updateSession(routingSession)
        routing.passkeyImport.resumeAfterLaunchPresentation()
    }

    /// Another app's credential export picked KeeForge. It goes into the
    /// database on screen when that one is unlocked, otherwise into the next
    /// database that unlocks.
    private func receivePasskeyImport(_ token: UUID) {
        let session = routingSession
        routing.passkeyImport.receive(token: token, destination: session?.isUnlocked == true ? session : nil)
    }

    private func openCreatedDatabase(_ createdDatabase: CreatedDatabase) {
        listViewModel.reload()
        if let id = sessionStore.activeSessionID {
            sessionStore.retire(id, force: true)
        }
        let session = sessionStore.adopt(DatabaseViewModel(createdDatabase: createdDatabase))
        sessionStore.activeSessionID = session.databaseReference.id
    }

    private func returnToDatabaseList() {
        if let id = sessionStore.activeSessionID {
            sessionStore.retire(id, force: true)
        }
        listViewModel.reload()
    }

    private func handleOpenURL(_ url: URL) {
        if CloudProviderRegistry.handleOpenURL(url) {
            return
        }

        routing.enrollment.updateSession(routingSession)
        switch AppRoutingCoordinator.classify(url) {
        case .enrollment(let uri):
            routing.enrollment.receiveEnrollment(uri, showing: routingSession)
            return
        case .invalidEnrollment(let alert):
            routing.enrollment.enrollmentAlert = alert
            return
        case .database:
            break
        }

        do {
            let reference = try listViewModel.addDatabase(from: url)
            openDatabaseAfterLaunchPresentation(reference)
        } catch DatabaseListStore.AddDatabaseError.duplicateFile(let existingReferenceID, _) {
            listViewModel.reload()
            if listViewModel.registryReadError == nil, let existing = listViewModel.databases.first(where: { $0.id == existingReferenceID }) {
                openDatabaseAfterLaunchPresentation(existing)
            }
        } catch {
            listViewModel.reload()
            if listViewModel.registryReadError == nil, let existing = listViewModel.databases.first(where: {
                $0.filename == url.lastPathComponent
            }) {
                openDatabaseAfterLaunchPresentation(existing)
            }
        }
    }


}

private enum RootSheet: Identifiable {
    case enrollment(PendingTOTPEnrollment)
    case passkeyImport(PendingPasskeyImport)

    var id: UUID {
        switch self {
        case .enrollment(let enrollment): enrollment.id
        case .passkeyImport(let pending): pending.id
        }
    }
}

private struct DeferredPresentationGate: Equatable {
    let requestID: UUID?
    let isBlocked: Bool
}

/// The system launches KeeForge with this activity once the user picked it as
/// the destination of another app's credential export.
private struct CredentialExchangeActivityHandler: ViewModifier {
    let receive: (UUID) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.onContinueUserActivity(ASCredentialExchangeActivity) { activity in
                if let token = CredentialExchange.importToken(from: activity) {
                    receive(token)
                }
            }
        } else {
            content
        }
    }
}

private struct LaunchRoutingView: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(.systemBackground), Color(.secondarySystemBackground)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)

                Text("KeeForge")
                    .font(.title2.weight(.semibold))

                ProgressView()
                    .controlSize(.regular)
            }
        }
    }
}
#endif
