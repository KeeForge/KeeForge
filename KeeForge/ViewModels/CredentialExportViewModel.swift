import AuthenticationServices
import Foundation

/// Export to Another App: hands every entry outside the recycle bin to the app
/// the user picks in the system's credential exchange flow, with its password,
/// websites, verification code, notes, card, custom fields and passkey; before
/// iOS and macOS 26.4, which read only passkeys, just the passkeys. A fresh
/// device-owner authentication comes first, whatever grace period the session
/// has, and secrets are decrypted only after the destination is picked. A lock
/// or database change at any step ends the export before anything is handed over.
@MainActor @Observable
final class CredentialExportViewModel {
    /// Runs the system flow; `entries` is called once the destination is picked.
    typealias Channel = @MainActor (
        _ entries: @MainActor () async throws -> [ExportedEntry]
    ) async throws -> Void

    enum Result: Equatable, Identifiable {
        case exported(Summary)
        case failed(String)

        var id: String {
            switch self {
            case .exported(let summary):
                "exported-\(summary.exportedCount)-\(summary.fieldReferenceCount)-\(summary.unreadableCount)-\(summary.emptyCount)"
            case .failed(let message): "failed-\(message)"
            }
        }
    }

    struct Summary: Equatable {
        var exportedCount = 0
        var fieldReferenceCount = 0
        var unreadableCount = 0
        var emptyCount = 0
    }

    /// Every candidate was skipped, so nothing is handed over; the summary says why.
    private struct NothingToExport: Error {}

    private(set) var isExporting = false
    var result: Result?
    let scope: CredentialExport.Scope

    private weak var session: DatabaseViewModel?

    init(session: DatabaseViewModel, scope: CredentialExport.Scope = CredentialExportViewModel.availableScope) {
        self.session = session
        self.scope = scope
    }

    /// Whether this OS offers the system's credential exchange.
    static var isAvailable: Bool {
        if #available(iOS 26.0, macOS 26.0, *) { return true }
        return false
    }

    /// What this OS's credential exchange can carry to another app.
    static var availableScope: CredentialExport.Scope {
        if #available(iOS 26.4, macOS 26.4, *) { return .everything }
        return .passkeys
    }

    /// The entries an export of `scope` offers from `session`.
    static func candidates(in session: DatabaseViewModel, scope: CredentialExport.Scope = availableScope) -> [KPEntry] {
        switch scope {
        case .passkeys: session.passkeyEntries
        case .everything: session.allEntries
        }
    }

    var candidateCount: Int {
        session.map { Self.candidates(in: $0, scope: scope).count } ?? 0
    }

    var canExport: Bool {
        guard Self.isAvailable, isExporting == false, let session, session.state == .unlocked else { return false }
        return Self.candidates(in: session, scope: scope).isEmpty == false
    }

    var confirmationTitle: String {
        switch scope {
        case .passkeys: String(localized: "Export Passkeys?")
        case .everything: String(localized: "Export Entries?")
        }
    }

    var confirmationMessage: String {
        let name = session?.databaseReference.displayName ?? ""
        return switch scope {
        case .passkeys:
            String(localized: "The app you choose next receives the passkeys in “\(name)”, including their private keys. Export only to an app you trust.")
        case .everything:
            String(localized: "The app you choose next receives the entries in “\(name)” with their passwords, verification codes, notes, custom fields, cards, Wi-Fi networks and passkeys. Attachments such as SSH keys, history and the recycle bin are not included. Export only to an app you trust.")
        }
    }

    var confirmationButtonTitle: String {
        switch scope {
        case .passkeys: String(localized: "Export \(candidateCount) Passkeys")
        case .everything: String(localized: "Export \(candidateCount) Entries")
        }
    }

    func export(from anchor: ASPresentationAnchor) async {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        await export { entries in
            try await CredentialExchange.export(from: anchor, entries: entries)
        }
    }

    func export(using channel: Channel) async {
        guard canExport, let session else { return }
        let databaseID = session.databaseReference.id
        let lockCycleID = session.lockCycleID
        let scope = scope

        guard session.secretAccess.canAuthenticateDeviceOwner else {
            result = .failed(String(localized: "Set up a device passcode or login password to export. KeeForge asks for it before any password or private key leaves the app."))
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

        var summary = Summary()
        do {
            try await channel { [weak self] in
                guard let self, let session = self.currentSession(databaseID: databaseID, lockCycleID: lockCycleID),
                      let sessionKey = session.sessionKey else {
                    throw CancellationError()
                }
                let entries = Self.candidates(in: session, scope: scope)
                let payload = await Task.detached(priority: .userInitiated) {
                    CredentialExport.payload(from: entries, scope: scope, sessionKey: sessionKey)
                }.value
                // The session may have locked while the secrets were being read.
                guard self.currentSession(databaseID: databaseID, lockCycleID: lockCycleID) != nil else {
                    throw CancellationError()
                }
                summary = Summary(
                    exportedCount: payload.entries.count,
                    fieldReferenceCount: payload.fieldReferenceCount,
                    unreadableCount: payload.unreadableCount,
                    emptyCount: payload.emptyCount
                )
                guard payload.entries.isEmpty == false else { throw NothingToExport() }
                return payload.entries
            }
        } catch is NothingToExport {
            guard currentSession(databaseID: databaseID, lockCycleID: lockCycleID) != nil else { return }
            result = .failed(([String(localized: "Nothing was exported.")] + summary.skippedLines).joined(separator: " "))
            return
        } catch {
            if Self.isCancellation(error) { return }
            result = .failed(String(localized: "Nothing was exported. Try again, or choose another app."))
            return
        }
        guard currentSession(databaseID: databaseID, lockCycleID: lockCycleID) != nil else { return }
        result = .exported(summary)
    }

    private func currentSession(databaseID: UUID, lockCycleID: Int) -> DatabaseViewModel? {
        guard let session, session.state == .unlocked, session.lockCycleID == lockCycleID,
              session.databaseReference.id == databaseID else { return nil }
        return session
    }

    private static func authenticationReason(for session: DatabaseViewModel) -> String {
        String(localized: "Export the entries in “\(session.databaseReference.displayName)” to another app")
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let error = error as? ASAuthorizationError, error.code == .canceled { return true }
        return false
    }
}

extension CredentialExportViewModel.Result {
    var title: String {
        switch self {
        case .exported: String(localized: "Export Complete")
        case .failed: String(localized: "Export Failed")
        }
    }

    var message: String {
        switch self {
        case .exported(let summary):
            return ([String(localized: "\(summary.exportedCount) entries were exported.")] + summary.skippedLines)
                .joined(separator: " ")
        case .failed(let message):
            return message
        }
    }
}

extension CredentialExportViewModel.Summary {
    /// One sentence per reason entries were left out.
    var skippedLines: [String] {
        var lines: [String] = []
        if fieldReferenceCount > 0 {
            lines.append(String(localized: "\(fieldReferenceCount) entries contain a field reference ({REF:…}) and were not exported."))
        }
        if unreadableCount > 0 {
            lines.append(String(localized: "\(unreadableCount) entries could not be read and were not exported."))
        }
        if emptyCount > 0 {
            lines.append(String(localized: "\(emptyCount) entries hold nothing another app can receive and were not exported."))
        }
        return lines
    }
}
