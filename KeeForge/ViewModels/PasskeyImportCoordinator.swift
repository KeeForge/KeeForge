import Foundation
import Observation

struct PendingPasskeyImport: Identifiable, Equatable {
    static let lifetime: TimeInterval = 5 * 60

    let id = UUID()
    /// The system's handle on the other app's export, not the export itself.
    let token: UUID
    let receivedAt: Date

    func isExpired(at date: Date) -> Bool {
        date.timeIntervalSince(receivedAt) > Self.lifetime
    }
}

enum PasskeyImportAlert: String, Identifiable {
    case unlockNeeded
    case expired

    var id: String { rawValue }
}

/// Routes another app's credential export, which the system delivers to
/// KeeForge as a token, to the Import Passkeys screen of an unlocked database.
///
/// The token waits at most `PendingPasskeyImport.lifetime` for a database to
/// unlock. Once the screen has appeared it has read the export, so a lock,
/// a database switch or closing the screen ends the import for good; it is
/// never parked again.
@MainActor @Observable
final class PasskeyImportCoordinator {
    typealias Session = TOTPEnrollmentCoordinator.Session

    struct DeferredPresentation: Identifiable {
        enum Content {
            case importScreen(UUID, Session)
            case alert(PasskeyImportAlert)
        }

        let id = UUID()
        let content: Content
    }

    /// Received and not yet on screen.
    private(set) var pendingImport: PendingPasskeyImport?
    /// On screen, or being presented, in the destination's window.
    private(set) var presentedImport: PendingPasskeyImport?
    var alert: PasskeyImportAlert?
    private(set) var deferredPresentation: DeferredPresentation?
    /// The database the import goes into. Nil until one is chosen or unlocks.
    private(set) var destination: Session?
    var destinationDatabaseID: UUID? { destination?.databaseID }
    var isLaunchPresentationPending = false
    @ObservationIgnored private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// A destination binds the import to that database (the Mac window it was
    /// aimed at); without one it goes to the next database that unlocks.
    func receive(token: UUID, destination: Session?) {
        pendingImport = PendingPasskeyImport(token: token, receivedAt: now())
        presentedImport = nil
        deferredPresentation = nil
        alert = nil
        self.destination = destination
        guard isLaunchPresentationPending == false else { return }
        if destination?.isUnlocked == true {
            deferImport()
        } else {
            alert = .unlockNeeded
        }
    }

    func resumeAfterLaunchPresentation() {
        guard discardExpiredImport() == false, pendingImport != nil else { return }
        if destination?.isUnlocked == true {
            deferImport()
        } else {
            deferAlert(.unlockNeeded)
        }
    }

    /// Supply the destination's session; while there is none, any session
    /// that might become one (iOS: the shown database; Mac: every window).
    func updateSession(_ session: Session?) {
        if let destination {
            guard let session, session.databaseID == destination.databaseID,
                  session.identity == destination.identity else {
                discardImport()
                return
            }
            guard session != destination else { return }
            if presentedImport != nil, pendingImport == nil {
                // The screen already read the export, which cannot be read again.
                discardImport()
                return
            }
            self.destination = session
            if session.isUnlocked == false {
                presentedImport = nil
                deferredPresentation = nil
                return
            }
        } else {
            guard let session, session.isUnlocked, pendingImport != nil else { return }
            destination = session
        }
        guard discardExpiredImport() == false, presentedImport == nil else { return }
        if case .alert(.unlockNeeded) = deferredPresentation?.content {
            deferredPresentation = nil
        }
        if alert == .unlockNeeded {
            alert = nil
        }
        deferImport()
    }

    func completeDeferredPresentation(id: UUID) {
        guard let request = deferredPresentation, request.id == id else { return }
        deferredPresentation = nil
        switch request.content {
        case .importScreen(let importID, let session):
            guard isLaunchPresentationPending == false, destination == session, session.isUnlocked,
                  pendingImport?.id == importID, discardExpiredImport() == false else { return }
            presentedImport = pendingImport
        case .alert(let alert):
            self.alert = alert
        }
    }

    /// The screen is up and reads the export now; from here on it owns it.
    func importDidAppear(id: UUID, session: Session) {
        guard destination == session, presentedImport?.id == id else { return }
        pendingImport = nil
    }

    /// The screen closed: imported, cancelled, or failed.
    func finishImport(id: UUID) {
        guard presentedImport?.id == id else { return }
        discardImport()
    }

    func canShowImport(id: UUID, session: Session) -> Bool {
        destination == session && session.isUnlocked && presentedImport?.id == id
    }

    @discardableResult
    func discardExpiredImport() -> Bool {
        guard let pendingImport, pendingImport.isExpired(at: now()) else { return false }
        discardImport()
        deferAlert(.expired)
        return true
    }

    func discardImport() {
        pendingImport = nil
        presentedImport = nil
        deferredPresentation = nil
        destination = nil
        if alert == .unlockNeeded {
            alert = nil
        }
    }

    private func deferImport() {
        guard isLaunchPresentationPending == false, let pendingImport,
              let destination, destination.isUnlocked else { return }
        // SwiftUI drops a sheet raised while another is dismissing, so the
        // host presents after a short delay.
        deferredPresentation = DeferredPresentation(content: .importScreen(pendingImport.id, destination))
    }

    private func deferAlert(_ alert: PasskeyImportAlert) {
        deferredPresentation = DeferredPresentation(content: .alert(alert))
    }
}

extension PasskeyImportAlert {
    var title: String {
        switch self {
        case .unlockNeeded:
            String(localized: "Unlock to Import Passkeys")
        case .expired:
            String(localized: "Passkey Import Expired")
        }
    }

    var message: String {
        switch self {
        case .unlockNeeded:
            String(localized: "Unlock the database you want to add the passkeys to. The import opens once it is unlocked.")
        case .expired:
            String(localized: "The passkeys were not imported because no database was unlocked in time. Export them again from the other app.")
        }
    }
}
