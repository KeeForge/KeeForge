import AuthenticationServices
import Foundation

/// Export Passkeys: hands every passkey outside the recycle bin to the app the
/// user picks in the system's credential exchange flow. A fresh device-owner
/// authentication comes first, whatever grace period the session has, and the
/// private keys are decrypted only after the destination is picked. A lock or
/// database change at any step ends the export before anything is handed over.
@MainActor @Observable
final class PasskeyExportViewModel {
    /// Runs the system flow; `passkeys` is called once the destination is picked.
    typealias Channel = @MainActor (
        _ passkeys: @MainActor () async throws -> [ExchangedPasskey]
    ) async throws -> Void

    enum Result: Equatable, Identifiable {
        case exported(count: Int, unreadableCount: Int)
        case failed(String)

        var id: String {
            switch self {
            case .exported(let count, let unreadableCount): "exported-\(count)-\(unreadableCount)"
            case .failed(let message): "failed-\(message)"
            }
        }
    }

    private(set) var isExporting = false
    var result: Result?

    private weak var session: DatabaseViewModel?

    init(session: DatabaseViewModel) {
        self.session = session
    }

    /// Whether this OS offers the system's credential exchange.
    static var isAvailable: Bool {
        if #available(iOS 26.0, macOS 26.0, *) { return true }
        return false
    }

    var passkeyCount: Int {
        session?.passkeyEntries.count ?? 0
    }

    var canExport: Bool {
        guard Self.isAvailable, isExporting == false, let session, session.state == .unlocked else { return false }
        return session.passkeyEntries.isEmpty == false
    }

    var confirmationTitle: String {
        String(localized: "Export Passkeys?")
    }

    var confirmationMessage: String {
        let name = session?.databaseReference.displayName ?? ""
        return String(localized: "The app you choose next receives the passkeys in “\(name)”, including their private keys. Export only to an app you trust.")
    }

    var confirmationButtonTitle: String {
        String(localized: "Export \(passkeyCount) Passkeys")
    }

    func export(from anchor: ASPresentationAnchor) async {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        await export { passkeys in
            try await CredentialExchange.export(from: anchor, passkeys: passkeys)
        }
    }

    func export(using channel: Channel) async {
        guard canExport, let session else { return }
        let databaseID = session.databaseReference.id
        let lockCycleID = session.lockCycleID

        guard session.secretAccess.canAuthenticateDeviceOwner else {
            result = .failed(String(localized: "Set up a device passcode or login password to export passkeys. KeeForge asks for it before any private key leaves the app."))
            return
        }

        isExporting = true
        result = nil
        defer { isExporting = false }

        do {
            try await session.secretAccess.authenticate(reason: Self.authenticationReason(for: session))
        } catch {
            return
        }

        var exportedCount = 0
        var unreadableCount = 0
        do {
            try await channel { [weak self] in
                guard let self, let session = self.currentSession(databaseID: databaseID, lockCycleID: lockCycleID),
                      let sessionKey = session.sessionKey else {
                    throw CancellationError()
                }
                let entries = session.passkeyEntries
                let payload = await Task.detached(priority: .userInitiated) {
                    PasskeyExport.payload(from: entries, sessionKey: sessionKey)
                }.value
                // The session may have locked while the keys were being read.
                guard self.currentSession(databaseID: databaseID, lockCycleID: lockCycleID) != nil,
                      payload.passkeys.isEmpty == false else {
                    throw CancellationError()
                }
                exportedCount = payload.passkeys.count
                unreadableCount = payload.unreadableCount
                return payload.passkeys
            }
        } catch {
            if Self.isCancellation(error) { return }
            result = .failed(String(localized: "The passkeys were not exported. Try again, or choose another app."))
            return
        }
        guard currentSession(databaseID: databaseID, lockCycleID: lockCycleID) != nil else { return }
        result = .exported(count: exportedCount, unreadableCount: unreadableCount)
    }

    private func currentSession(databaseID: UUID, lockCycleID: Int) -> DatabaseViewModel? {
        guard let session, session.state == .unlocked, session.lockCycleID == lockCycleID,
              session.databaseReference.id == databaseID else { return nil }
        return session
    }

    private static func authenticationReason(for session: DatabaseViewModel) -> String {
        String(localized: "Export the passkeys in “\(session.databaseReference.displayName)” to another app")
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let error = error as? ASAuthorizationError, error.code == .canceled { return true }
        return false
    }
}

extension PasskeyExportViewModel.Result {
    var title: String {
        switch self {
        case .exported: String(localized: "Passkeys Exported")
        case .failed: String(localized: "Passkeys Not Exported")
        }
    }

    var message: String {
        switch self {
        case .exported(let count, let unreadableCount):
            let exported = String(localized: "\(count) passkeys were exported.")
            guard unreadableCount > 0 else { return exported }
            return exported + " " + String(localized: "\(unreadableCount) passkeys could not be read and were not exported.")
        case .failed(let message):
            return message
        }
    }
}
