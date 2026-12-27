import Foundation

/// Everything one credential exchange export brings, read into entries.
/// Holds private keys and passwords in plaintext: keep it only as long as the
/// import screen is open.
struct CredentialImportPreview: Sendable {
    let passkeys: PasskeyImportPreview
    let items: ItemImportPreview
    /// Indices of `items.items` that look like an entry the database already
    /// holds, or like an earlier item of the export.
    let likelyDuplicateItems: Set<Int>
    /// Credentials of kinds KeeForge does not import, such as addresses.
    let otherCredentialCount: Int

    var sourceName: String { passkeys.sourceName }
}

/// State for the Import screen (`../Views/DatabaseList/CredentialImportView.swift`),
/// which another app's credential export opens. Adding and saving the entries
/// lives in `DatabaseViewModel.importEntries`, injected as a closure so this
/// model tests without an unlocked session.
@MainActor @Observable
final class CredentialImportViewModel {
    typealias ImportOperation = @MainActor (
        _ drafts: [EntryDraftPayload],
        _ groupID: UUID
    ) async throws -> DatabaseViewModel.PasswordImportOutcome
    /// Fetches what the other app exported. The system's token is good for
    /// one read, so it runs once per screen.
    typealias Loader = @Sendable () async throws -> ExchangedCredentialBatch

    enum LoadFailure: Error {
        /// The system cannot report extension state that an import would lose.
        case systemUpdateRequired
    }

    struct Summary: Equatable {
        let importedCount: Int
        let skippedCount: Int
        let outcome: DatabaseViewModel.PasswordImportOutcome
    }

    private(set) var preview: CredentialImportPreview?
    private(set) var summary: Summary?
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    private(set) var isImporting = false
    /// Set once the export has been read or the read failed: there is no second read.
    private(set) var hasFinishedLoading = false
    var skipsLikelyDuplicates = true
    var destinationGroupID: UUID

    private let existingPasskeys: @MainActor () -> Set<PasskeyImport.Identity>
    private let duplicateCandidates: @MainActor () -> ItemImportDuplicateCandidates
    private let importOperation: ImportOperation
    private let loader: Loader
    private var loadID = 0
    private var hasStartedLoading = false

    init(
        destinationGroupID: UUID,
        existingPasskeys: @escaping @MainActor () -> Set<PasskeyImport.Identity>,
        duplicateCandidates: @escaping @MainActor () -> ItemImportDuplicateCandidates,
        importOperation: @escaping ImportOperation,
        loader: @escaping Loader
    ) {
        self.destinationGroupID = destinationGroupID
        self.existingPasskeys = existingPasskeys
        self.duplicateCandidates = duplicateCandidates
        self.importOperation = importOperation
        self.loader = loader
    }

    var itemsToImport: [ItemImportPreview.Item] {
        guard let preview else { return [] }
        guard skipsLikelyDuplicates else { return preview.items.items }
        return preview.items.items.indices
            .filter { preview.likelyDuplicateItems.contains($0) == false }
            .map { preview.items.items[$0] }
    }

    /// Whether the preview, with the duplicate choice applied, adds any entry.
    var hasAnythingToImport: Bool {
        guard let preview else { return false }
        return itemsToImport.isEmpty == false || preview.passkeys.items.isEmpty == false
    }

    var canImport: Bool {
        isLoading == false && isImporting == false && summary == nil && hasAnythingToImport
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
        let candidates = duplicateCandidates()
        let loader = self.loader
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let batch = try await loader()
                let items = ItemImport.preview(of: batch.items)
                return CredentialImportPreview(
                    passkeys: PasskeyImport.preview(of: batch, existing: existing),
                    items: items,
                    likelyDuplicateItems: items.likelyDuplicates(existing: candidates),
                    otherCredentialCount: batch.otherCredentialCount
                )
            }.value
            // Leaving the screen or locking supersedes this read.
            guard currentLoadID == loadID else { return }
            preview = loaded
        } catch LoadFailure.systemUpdateRequired {
            guard currentLoadID == loadID else { return }
            errorMessage = String(localized: "Importing from another app needs a newer system version. Update this device, then export the items again.")
        } catch {
            guard currentLoadID == loadID else { return }
            errorMessage = String(localized: "KeeForge could not read the items from the other app. Export them again from that app.")
        }
    }

    func performImport() async {
        guard canImport, let preview else { return }
        let items = itemsToImport
        let drafts = items.map(\.draft) + preview.passkeys.items.map(\.draft)
        let skippedCount = preview.passkeys.skippedPasskeys.count + preview.items.skippedItems.count
            + preview.items.items.count - items.count

        isImporting = true
        errorMessage = nil
        defer { isImporting = false }

        do {
            let outcome = try await importOperation(drafts, destinationGroupID)
            summary = Summary(importedCount: drafts.count, skippedCount: skippedCount, outcome: outcome)
            discardPreview()
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    /// Drops every private key and password read from the other app's export.
    /// The screen calls it when it goes away and when the database locks; the
    /// export cannot be read again.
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
            String(localized: "Unlock the database to import the items.")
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

extension ItemImportPreview.SkipReason {
    var title: String {
        switch self {
        case .severalOfAKind:
            String(localized: "Holds more than one password, verification code, card, Wi-Fi network or SSH key")
        case .unsupportedVerificationCode:
            String(localized: "Verification code KeeForge can’t generate")
        case .invalidText:
            String(localized: "Contains characters a database can’t store")
        case .noLoginData:
            String(localized: "No login data")
        case .fieldReference:
            String(localized: "Contains a field reference ({REF:…})")
        case .unsupportedSSHKey:
            String(localized: "Unsupported or invalid SSH key")
        }
    }
}
