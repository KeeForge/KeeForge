import Foundation

/// State for the Import Passkeys screen (`../Views/DatabaseList/PasskeyImportView.swift`),
/// which another app's credential export opens. Adding and saving the entries
/// lives in `DatabaseViewModel.importEntries`, injected as a closure so this
/// model tests without an unlocked session.
@MainActor @Observable
final class PasskeyImportViewModel {
    typealias ImportOperation = @MainActor (
        _ drafts: [EntryDraftPayload],
        _ groupID: UUID
    ) async throws -> DatabaseViewModel.PasswordImportOutcome
    /// Fetches what the other app exported. The system's token is good for
    /// one read, so it runs once per screen.
    typealias Loader = @Sendable () async throws -> ExchangedPasskeyBatch

    enum LoadFailure: Error {
        /// The system cannot report extension state that an import would lose.
        case systemUpdateRequired
    }

    struct Summary: Equatable {
        let importedCount: Int
        let skippedCount: Int
        let outcome: DatabaseViewModel.PasswordImportOutcome
    }

    private(set) var preview: PasskeyImportPreview?
    private(set) var summary: Summary?
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    private(set) var isImporting = false
    /// Set once the export has been read or the read failed: there is no second read.
    private(set) var hasFinishedLoading = false
    var destinationGroupID: UUID

    private let existingPasskeys: @MainActor () -> Set<PasskeyImport.Identity>
    private let importOperation: ImportOperation
    private let loader: Loader
    private var loadID = 0
    private var hasStartedLoading = false

    init(
        destinationGroupID: UUID,
        existingPasskeys: @escaping @MainActor () -> Set<PasskeyImport.Identity>,
        importOperation: @escaping ImportOperation,
        loader: @escaping Loader
    ) {
        self.destinationGroupID = destinationGroupID
        self.existingPasskeys = existingPasskeys
        self.importOperation = importOperation
        self.loader = loader
    }

    var canImport: Bool {
        isLoading == false && isImporting == false && summary == nil && preview?.items.isEmpty == false
    }

    func load() async {
        guard hasStartedLoading == false else { return }
        hasStartedLoading = true
        let currentLoadID = loadID
        isLoading = true
        defer {
            if currentLoadID == loadID {
                isLoading = false
                hasFinishedLoading = true
            }
        }

        let existing = existingPasskeys()
        let loader = self.loader
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                PasskeyImport.preview(of: try await loader(), existing: existing)
            }.value
            // Leaving the screen or locking supersedes this read.
            guard currentLoadID == loadID else { return }
            preview = loaded
        } catch LoadFailure.systemUpdateRequired {
            guard currentLoadID == loadID else { return }
            errorMessage = String(localized: "Importing passkeys needs a newer system version. Update this device, then export the passkeys again.")
        } catch {
            guard currentLoadID == loadID else { return }
            errorMessage = String(localized: "KeeForge could not read the passkeys from the other app. Export them again from that app.")
        }
    }

    func performImport() async {
        guard canImport, let preview else { return }
        let drafts = preview.items.map(\.draft)

        isImporting = true
        errorMessage = nil
        defer { isImporting = false }

        do {
            let outcome = try await importOperation(drafts, destinationGroupID)
            summary = Summary(
                importedCount: drafts.count,
                skippedCount: preview.skippedPasskeys.count,
                outcome: outcome
            )
            discardPreview()
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    /// Drops every private key read from the other app's export. The screen
    /// calls it when it goes away and when the database locks; the export
    /// cannot be read again.
    func discardPreview() {
        loadID += 1
        hasStartedLoading = true
        if isLoading {
            isLoading = false
            hasFinishedLoading = true
        }
        preview = nil
    }

    private static func message(for error: Error) -> String {
        switch error {
        case DatabaseViewModel.PasswordImportFailure.destinationUnavailable:
            String(localized: "The selected group no longer exists. Choose another group.")
        case DatabaseViewModel.PasswordImportFailure.saveInProgress:
            String(localized: "KeeForge is still saving this database. Try again in a moment.")
        case DatabaseViewModel.PasswordImportFailure.databaseChanged:
            String(localized: "This database changed while the entries were being prepared. Import again to add them.")
        case DatabaseViewModel.PasswordImportFailure.sessionUnavailable:
            String(localized: "Unlock the database to import passkeys.")
        default:
            error.localizedDescription
        }
    }
}

extension PasskeyImportPreview.SkipReason {
    var title: String {
        switch self {
        case .alreadyInDatabase:
            String(localized: "Already in this database")
        case .duplicateInExport:
            String(localized: "Listed twice in the export")
        case .unsupportedKey:
            String(localized: "Key type not supported")
        case .extensionState:
            String(localized: "Contains extension data, such as PRF")
        case .invalidData:
            String(localized: "Incomplete or invalid passkey")
        case .fieldReference:
            String(localized: "Contains a field reference ({REF:…})")
        }
    }
}
