import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import KDBXKit
import KDBXXML
import SiteMatching

enum DatabaseSaveError: Error, LocalizedError, Identifiable, Equatable, Sendable {
    case databaseIsReadOnly
    case databaseLocationUnavailable
    case saveContextUnavailable
    case writeScopeRequired
    case notAuthenticated
    case networkUnavailable
    case fileNotFound
    case unknown(String)

    var id: String {
        switch self {
        case .unknown(let message):
            "unknown:\(message)"
        case .databaseIsReadOnly:
            "databaseIsReadOnly"
        case .databaseLocationUnavailable:
            "databaseLocationUnavailable"
        case .saveContextUnavailable:
            "saveContextUnavailable"
        case .writeScopeRequired:
            "writeScopeRequired"
        case .notAuthenticated:
            "notAuthenticated"
        case .networkUnavailable:
            "networkUnavailable"
        case .fileNotFound:
            "fileNotFound"
        }
    }

    var errorDescription: String? {
        switch self {
        case .databaseIsReadOnly:
            SaveError.databaseIsReadOnly.localizedDescription
        case .databaseLocationUnavailable:
            SaveError.databaseLocationUnavailable.localizedDescription
        case .saveContextUnavailable:
            SaveError.saveContextUnavailable.localizedDescription
        case .writeScopeRequired:
            CloudProviderError.writeScopeRequired.localizedDescription
        case .notAuthenticated:
            CloudProviderError.notAuthenticated.localizedDescription
        case .networkUnavailable:
            CloudProviderError.networkUnavailable.localizedDescription
        case .fileNotFound:
            CloudProviderError.fileNotFound.localizedDescription
        case .unknown(let message):
            message
        }
    }

    var isWriteScopeRequired: Bool {
        self == .writeScopeRequired
    }

    init(_ error: Error) {
        if let failure = error as? LocalSaveBeforeReplacementFailure {
            self.init(failure.underlying)
            return
        }
        switch error {
        case let saveError as SaveError:
            switch saveError {
            case .databaseIsReadOnly:
                self = .databaseIsReadOnly
            case .databaseLocationUnavailable:
                self = .databaseLocationUnavailable
            case .saveContextUnavailable:
                self = .saveContextUnavailable
            case .reencryptionVerificationFailed, .rekeyAppliedRemotely:
                self = .unknown(saveError.localizedDescription)
            }
        case let cloudError as CloudProviderError:
            switch cloudError {
            case .writeScopeRequired:
                self = .writeScopeRequired
            case .notAuthenticated:
                self = .notAuthenticated
            case .networkUnavailable:
                self = .networkUnavailable
            case .fileNotFound:
                self = .fileNotFound
            default:
                self = .unknown(cloudError.localizedDescription)
            }
        default:
            self = .unknown(error.localizedDescription)
        }
    }
}

/// Why `DatabaseViewModel.mergeAndSave` produced no write. Every case leaves
/// the draft and the conflict untouched, so the user still has Reload and Save
/// as Conflict Copy.
///
/// Declared outside the view model so the off-main merge can throw it.
enum DatabaseMergeFailure: String, Error, Identifiable, Equatable, Sendable {
    /// The other copy would not open with this database's master key, or is a
    /// KDBX 3.1 file the writer cannot produce.
    case remoteUnreadable
    /// The two files store attachments differently and something points into
    /// the pool, so grafted references could resolve to other bytes.
    case attachmentsDiverged
    /// State the merge needs is missing — no unlocked session, no conflict to
    /// merge, or a save already in flight.
    case sessionUnavailable

    var id: String { rawValue }

    var message: String {
        switch self {
        case .remoteUnreadable:
            String(localized: "The other copy of this database could not be opened. It may use a different master key, or be an older KDBX 3.1 file. Reload the database or save your changes as a conflict copy instead.")
        case .attachmentsDiverged:
            String(localized: "The two copies store their attachments differently, so merging them could point an attachment at the wrong file. Reload the database or save your changes as a conflict copy instead.")
        case .sessionUnavailable:
            String(localized: "This database is not ready to merge right now. Reload it or save your changes as a conflict copy instead.")
        }
    }
}

/// What opens a file picked for Merge from File. Used once and never stored.
struct FileMergeKey: Sendable {
    let password: String
    let keyFileData: Data?
}

/// A finished merge waiting for the user's go-ahead, tied to the session state it was made from.
struct FileMergeProposal: Sendable {
    let result: DatabaseFileMerge.Result
    fileprivate let base: DatabaseDraft
    fileprivate let lockCycleID: Int
    fileprivate let contentRevision: Int
    fileprivate let openTimeSHA512: Data

    var changes: DatabaseFileMerge.Changes { result.changes }
}

enum FileMergeOutcome: Equatable, Sendable {
    case saved
    /// The save took effect; the message says what could not be confirmed about it.
    case savedWithWarning(message: String)
    /// The save may not have reached the database; the message says what to do.
    case unconfirmed(message: String)
}

/// Why Merge from File wrote nothing (`DatabaseFileMerge.Failure` has the reasons the two files themselves give).
enum FileMergeFailure: Error, Equatable, Sendable {
    case wrongKey
    case keyFileUnreadable
    case unreadable
    /// KDBX 3.1 keeps attachments in the XML, where the merge does not read them.
    case legacyFormat
    /// Unsaved edits, a running save or sync, or a conflict that has to be settled first.
    case unfinishedChanges
    /// The open database changed after the merge was prepared.
    case databaseChanged
    /// The stored file is no longer the version that is open.
    case fileChanged
    case sessionUnavailable
}

/// Why merging an AutoFill save wrote nothing. Every pending-upload case
/// leaves the upload and its bytes in place; a pending local save that cannot
/// be merged has been moved into the backups by the time it is reported.
enum PendingUploadMergeFailure: Error, Equatable, Sendable {
    case localSourceRecovery
    case localSaveDurability
    case localSaveBookkeeping
    case localSaveUnknown
    /// The change's bytes are gone from this device, or were saved under a
    /// master key the database no longer uses.
    case changeUnavailable
    /// The change is on this device, but no file is proven to hold it
    /// (`PendingUploadRecovery.Lookup.unidentified`).
    case changeUnidentified
    /// The change would not open with this database's master key.
    case changeUnreadable(PendingUploadRecovery.Location)
    /// See `DatabaseMergeFailure.attachmentsDiverged`.
    case attachmentsDiverged(PendingUploadRecovery.Location)
    /// A pending local save and the database file store their attachments
    /// differently; the save is in the backup at this URL.
    case attachmentsDivergedFromFile(backup: URL)
    /// The cloud copy moved on since the session's copy was synced: between
    /// opening and uploading the merge, or before a manual-policy open that
    /// did not check. Reopening is no way out under the manual policy, so the
    /// message points at Sync Now, which works under either policy.
    case cloudChanged
    /// No unlocked, writable session, a save conflict still standing, or a
    /// save already in flight.
    case sessionUnavailable

    var offersLocalRecovery: Bool {
        switch self {
        case .localSourceRecovery, .localSaveDurability, .localSaveBookkeeping, .localSaveUnknown: true
        default: false
        }
    }

    /// Only names Export Copy (Share on iOS) while the cache still is the change: once the
    /// database has been opened, the cache is the cloud copy and exporting it
    /// would hand the user the version without their change.
    var message: String {
        switch self {
        case .localSaveDurability:
            SaveDurabilityWarning().localizedDescription + " " + PendingLocalSaveStore.OwnershipError.recoveryRequired.localizedDescription
        case .localSaveBookkeeping:
            SaveBookkeepingWarning().localizedDescription
        case .localSaveUnknown:
            SaveUnknownOutcomeWarning(scope: .databaseFile).localizedDescription
        case .localSourceRecovery:
            PendingLocalSaveStore.OwnershipError.recoveryRequired.localizedDescription
        case .changeUnavailable:
            #if os(macOS)
            String(localized: "The change saved through AutoFill is no longer stored on this device, or it was saved before the master key changed. Use Discard Pending Upload in the Database menu to clear the conflict.")
            #else
            String(localized: "The change saved through AutoFill is no longer stored on this device, or it was saved before the master key changed. Use Discard Pending Upload in the database list to clear the conflict.")
            #endif
        case .changeUnidentified:
            #if os(macOS)
            String(localized: "KeeForge can't tell which copy on this device holds the change saved through AutoFill, so nothing was merged. The change may already be in this database; otherwise look for it in the backups in Database Settings and export that backup to merge it in another KeePass app. Once the change is merged, use Discard Pending Upload in the Database menu to clear the conflict.")
            #else
            String(localized: "KeeForge can't tell which copy on this device holds the change saved through AutoFill, so nothing was merged. The change may already be in this database; otherwise look for it in the backups in Database Details and export that backup to merge it in another KeePass app. Once the change is merged, use Discard Pending Upload in the database list to clear the conflict.")
            #endif
        case .changeUnreadable(.cache):
            #if os(macOS)
            String(localized: "The change saved through AutoFill could not be opened with this database's master key. To merge it in another KeePass app, use Export Copy in the database list.")
            #else
            String(localized: "The change saved through AutoFill could not be opened with this database's master key. To merge it in another KeePass app, use Share in the database list.")
            #endif
        case .changeUnreadable(.backup(let url)):
            #if os(macOS)
            String(localized: "The change saved through AutoFill could not be opened with this database's master key. It is kept in the backup from \(Self.backupLabel(for: url)) in Database Settings. Export that backup to merge it in another KeePass app.")
            #else
            String(localized: "The change saved through AutoFill could not be opened with this database's master key. It is kept in the backup from \(Self.backupLabel(for: url)) in Database Details. Export that backup to merge it in another KeePass app.")
            #endif
        case .attachmentsDiverged(.cache):
            #if os(macOS)
            String(localized: "The change saved through AutoFill and the cloud copy store their attachments differently, so merging them could point an attachment at the wrong file. To merge it in another KeePass app, use Export Copy in the database list.")
            #else
            String(localized: "The change saved through AutoFill and the cloud copy store their attachments differently, so merging them could point an attachment at the wrong file. To merge it in another KeePass app, use Share in the database list.")
            #endif
        case .attachmentsDiverged(.backup(let url)):
            #if os(macOS)
            String(localized: "The change saved through AutoFill and the cloud copy store their attachments differently, so merging them could point an attachment at the wrong file. It is kept in the backup from \(Self.backupLabel(for: url)) in Database Settings. Export that backup to merge it in another KeePass app.")
            #else
            String(localized: "The change saved through AutoFill and the cloud copy store their attachments differently, so merging them could point an attachment at the wrong file. It is kept in the backup from \(Self.backupLabel(for: url)) in Database Details. Export that backup to merge it in another KeePass app.")
            #endif
        case .attachmentsDivergedFromFile(let url):
            #if os(macOS)
            String(localized: "The change saved through AutoFill and this database store their attachments differently, so merging them could point an attachment at the wrong file. It is kept in the backup from \(Self.backupLabel(for: url)) in Database Settings. Export that backup to merge it in another KeePass app.")
            #else
            String(localized: "The change saved through AutoFill and this database store their attachments differently, so merging them could point an attachment at the wrong file. It is kept in the backup from \(Self.backupLabel(for: url)) in Database Details. Export that backup to merge it in another KeePass app.")
            #endif
        case .cloudChanged:
            #if os(macOS)
            String(localized: "The cloud copy has changed since this database was last synced. Nothing was lost. Choose Sync Now in the Database menu to get the latest copy, then choose Merge Changes again.")
            #else
            String(localized: "The cloud copy has changed since this database was last synced. Nothing was lost. Use Sync Now in Database Details to get the latest copy, then choose Merge Changes again.")
            #endif
        case .sessionUnavailable:
            String(localized: "The change can't be merged right now. Make sure the database is editable and has no unresolved save conflict, then try again.")
        }
    }

    /// The label Database Details shows for the same backup row.
    private static func backupLabel(for url: URL) -> String {
        DatabaseExportService.backupDate(fromFilename: url.lastPathComponent)?.formatted(.dateTime)
            ?? url.lastPathComponent
    }
}

enum BiometricAutoUnlockPolicy {
    static var allowsAutomaticUnlock: Bool {
        #if os(iOS)
        var isiOSAppOnVision = false
        if #available(iOS 26.1, *) {
            isiOSAppOnVision = ProcessInfo.processInfo.isiOSAppOnVision
        }
        return allowsAutomaticUnlock(
            isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac,
            isiOSAppOnVision: isiOSAppOnVision
        )
        #elseif os(macOS)
        return true
        #else
        return false
        #endif
    }

    static func allowsAutomaticUnlock(isiOSAppOnMac: Bool, isiOSAppOnVision: Bool) -> Bool {
        !isiOSAppOnMac && !isiOSAppOnVision
    }
}

@MainActor @Observable
final class DatabaseViewModel {
    struct LocalDatabaseReadResult: Sendable {
        let url: URL
        let data: Data
        var sourceIdentity: PendingLocalSaveStore.TargetIdentity? = nil
        var bookmarkRenewal: DatabaseListStore.DatabaseBookmarkRenewal? = nil
    }

    struct ReloadedDatabase: Sendable {
        let reference: DatabaseReference
        let rootGroup: KPGroup
        let meta: KPMeta
        let formatVersion: KDBXContainer.FileVersion
        let sessionKey: SymmetricKey
        let openTimeSHA512: Data
        let binaryPool: BinaryPool
        /// Nil for local databases and for reloads that did not go through
        /// the cloud coordinator.
        var cloudSyncStatus: CloudSyncResolution.Status? = nil
        var encryptedSnapshot: Data? = nil
    }

    /// What the last Sync Now found, shown until dismissed or superseded.
    enum CloudSyncOutcome: Equatable, Sendable {
        case upToDate
        case updated
        /// A newer copy reached the cache, but editing started before it
        /// could replace the open database; the next save meets it as a
        /// conflict and offers to merge.
        case updateWaitsForSave
        /// A newer copy reached the cache, but the YubiKey answered the old
        /// copy's challenge; only a fresh unlock can open the new one.
        case updateWaitsForUnlock
        /// The cloud copy is still the queued changes' base, but the drainer
        /// could not deliver them; they stay queued on this device.
        case uploadsPending
        case failed(String)

        var message: String {
            switch self {
            case .upToDate:
                String(localized: "This database is up to date.")
            case .updated:
                String(localized: "Updated with the latest changes from the cloud.")
            case .updateWaitsForSave:
                String(localized: "A newer copy was downloaded. When you save, KeeForge will ask how to combine it with your changes.")
            case .updateWaitsForUnlock:
                String(localized: "A newer copy was downloaded. Lock the database and unlock it again with your YubiKey to open it.")
            case .uploadsPending:
                String(localized: "Some changes couldn’t be uploaded yet. They’re still saved on this device.")
            case .failed(let message):
                message
            }
        }
    }

    struct PendingLockRequest: Identifiable, Equatable, Sendable {
        /// Which unsaved state is holding the lock, and so which UI owns the
        /// decision: only the editor can resolve its own fields.
        enum Reason: String, Equatable, Sendable {
            case openEditor
            case draft
        }

        let manuallyTriggered: Bool
        let reason: Reason
        let cause: LockCause

        var requiresAuthenticationToContinueEditing: Bool {
            manuallyTriggered == false
        }

        var id: String {
            "\(manuallyTriggered ? "manual" : "automatic").\(reason.rawValue)"
        }
    }

    /// Why an open session last locked, for the locked window. Not secret.
    enum LockCause: Equatable, Sendable {
        /// The user locked it: the Lock command, a database switch or a window close.
        case manual
        /// The auto-lock timeout ran out; carries the setting in force when it was asked for.
        case inactivity(SettingsService.AutoLockTimeout)
        /// The app went to the background on iOS, or `MacLockMonitor` saw the user leave.
        case background
        /// Anything else the app locks for itself, such as removal from the list.
        case system
    }

    /// Whether the unlock form can offer the saved quick-unlock key.
    enum BiometricUnlockAvailability: Equatable, Sendable {
        case available
        /// A saved key that is not due exists, but no biometric or Apple Watch can release it now.
        case unavailableWithStoredKey
        case none
    }

    struct GroupDeletionSummary: Equatable, Sendable {
        let name: String
        let entryCount: Int
        let nestedGroupCount: Int
    }

    /// One row of the "Move to Group" picker: a group that can receive the
    /// moved item, with its tree depth for indentation. The current parent is
    /// flagged rather than omitted so the picker can show where the item
    /// already lives instead of presenting a hole in the tree.
    struct MoveDestinationOption: Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
        let depth: Int
        let isCurrentParent: Bool
    }

    enum State: Sendable, Equatable {
        case locked
        case unlocking
        /// Open, but nothing may use it until its unconfirmed master-key change is checked (`CloudKeyCheckViewModel.isBlocking`).
        case awaitingKeyCheck
        case unlocked
        case error(DatabaseOpenFailure)
    }

    enum BiometricUnlockOutcome: Sendable, Equatable {
        case unlocked
        case failed
        /// LocalAuthentication refused to present its prompt because the app
        /// was not foreground-active (`LAError.notInteractive`). Nothing was
        /// shown to the user, so the database stays locked and the caller may
        /// try again once the scene activates.
        case promptUnavailable
        /// The user picked the password fallback inside the biometric prompt.
        case passwordFallback
        /// The user, the system, or the app dismissed the prompt.
        case cancelled
    }

    /// How an attempt to merge pending AutoFill saves into the file ended.
    enum PendingLocalSaveMergeResult: Equatable, Sendable {
        /// Nothing was pending, the saves were merged or set aside, or the
        /// merge is waiting for something that will let it run again.
        case settledOrDeferred
        /// The file changed since this session opened it, so the merged tree
        /// could not be saved. Waiting does not help: only a reload gives the
        /// session a baseline the merge can save against.
        case fileChangedSinceOpen
    }

    /// Typed rejection reasons for `changeMasterKey`. Presentation strings are
    /// the caller's responsibility.
    enum RekeyError: Error, Equatable, Sendable {
        case sessionUnavailable
        case databaseIsReadOnly
        case saveInProgress
        case unsavedChanges
        case missingKeyComponent
        case pendingUploadsExist
        case conflict
    }

    /// Typed rejection reasons for `changeEncryptionSettings`. Presentation
    /// strings are the caller's responsibility.
    enum EncryptionSettingsError: Error, Equatable, Sendable {
        case sessionUnavailable
        case databaseIsReadOnly
        case saveInProgress
        case unsavedChanges
        case pendingUploadsExist
        case conflict
    }

    enum SortOrder: String, CaseIterable, Sendable {
        case title = "Title"
        case createdDate = "Date Created"
        case modifiedDate = "Date Modified"
        /// The order the KDBX file stores, as KeePass 2's "No Sort".
        case databaseOrder = "Database Order"

        /// Localized display text. `rawValue` is persisted in `UserDefaults`
        /// and must stay stable (English) across locales.
        var title: String {
            switch self {
            case .title:
                String(localized: "Title")
            case .createdDate:
                String(localized: "Date Created")
            case .modifiedDate:
                String(localized: "Date Modified")
            case .databaseOrder:
                String(localized: "Database Order")
            }
        }

        var usesDirection: Bool { self != .databaseOrder }
    }

    typealias CloudSyncOperation = @Sendable (
        _ reference: DatabaseReference,
        _ progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CloudSyncResolution
    typealias LocalDatabaseReadOperation = @Sendable (DatabaseReference) async throws -> LocalDatabaseReadResult
    typealias LocalSaveOperation = @Sendable (
        _ draft: DatabaseDraft,
        _ reference: DatabaseReference,
        _ compositeKey: SymmetricKey,
        _ openTimeSHA512: Data,
        _ reconciledRemoteSHA512: Data?,
        _ newCompositeKey: SymmetricKey?,
        _ encryptionSettings: EncryptionSettingsChange?
    ) async throws -> SaveResult
    typealias CloudSaveOperation = @Sendable (
        _ draft: DatabaseDraft,
        _ reference: DatabaseReference,
        _ compositeKey: SymmetricKey,
        _ openTimeSHA512: Data,
        _ reconciledRemoteSHA512: Data?,
        _ expectedRev: String?,
        _ newCompositeKey: SymmetricKey?,
        _ encryptionSettings: EncryptionSettingsChange?
    ) async throws -> SaveResult
    typealias ConflictCopyEncryptionOperation = @Sendable (
        _ draft: DatabaseDraft,
        _ compositeKey: SymmetricKey,
        _ sourceData: Data
    ) async throws -> Data
    typealias LocalConflictCopyOperation = @Sendable (
        _ reference: DatabaseReference,
        _ filename: String,
        _ bytes: Data
    ) async throws -> Void
    typealias CloudConflictCopyOperation = @Sendable (
        _ reference: DatabaseReference,
        _ fileID: String,
        _ bytes: Data,
        _ batchID: UUID
    ) async throws -> Void
    typealias ReloadOperation = @Sendable (
        _ reference: DatabaseReference,
        _ compositeKey: SymmetricKey
    ) async throws -> ReloadedDatabase
    /// Biometric authentication plus the keychain reads it gates, as one step:
    /// the `LAContext` that authorizes the reads never leaves the operation.
    typealias BiometricCompositeKeyOperation = @Sendable (
        _ reference: DatabaseReference,
        _ reason: String
    ) async throws -> QuickUnlockKeys
    /// Keychain-only cloud effects share the bounded publication worker.
    typealias QuickUnlockKeyPersistOperation = @Sendable (
        _ keys: QuickUnlockKeys,
        _ reference: DatabaseReference,
        _ masterKeyEntered: Bool
    ) -> Bool
    /// Replaces the express-unlock item after a save; nil only drops it.
    typealias LocalReadKeyPersistOperation = @Sendable (QuickUnlockKeys, DatabaseReference, Bool) -> Bool
    typealias ExpressUnlockKeySaveOperation = @Sendable (_ key: ExpressUnlockKey?, _ reference: DatabaseReference) -> Void
    typealias PendingUploadMarkerCheck = @Sendable (_ reference: DatabaseReference) -> Bool
    typealias StoredKeyPresenceCheck = @Sendable (_ reference: DatabaseReference) -> Bool
    typealias StoredKeyStoreOperation = @Sendable (_ compositeKey: SymmetricKey, _ reference: DatabaseReference) throws -> Void
    typealias StoredKeyDeleteOperation = @Sendable (_ reference: DatabaseReference) -> Void
    /// Injected so tests can drive the no-authentication-available branch.
    typealias DeviceOwnerAuthAvailabilityCheck = @MainActor () -> Bool
    typealias QuickUnlockAvailabilityCheck = @MainActor () -> Bool
    typealias HardwareKeyResponseOperation = @MainActor (
        _ challenge: Data,
        _ configuration: HardwareKeyConfiguration
    ) async throws -> Data
    typealias HardwareKeyTransportsProvider = @MainActor () -> [HardwareKeyConfiguration.Transport]
    /// Builds the draft an import saves. Injected so tests can hold it open
    /// and change the session underneath it.
    typealias ImportStagingOperation = @Sendable (
        _ base: DatabaseDraft,
        _ drafts: [EntryDraftPayload],
        _ groupID: UUID
    ) async throws -> DatabaseDraft

    private static let sortOrderKey = "KeeForge.sortOrder"
    private static let sortAscendingKey = "KeeForge.sortAscending"
    /// Shared with tests so status-message assertions stay locale-agnostic.
    static let decryptingStatusMessage = String(localized: "Decrypting your database securely...")
    private static let sharedCloudRefreshMinimumInterval: TimeInterval = 30
    private static let localDatabaseReadTimeout: Duration = .seconds(10)

    private enum SharedCacheRefreshFingerprint: Equatable {
        case local(url: URL, modificationDate: Date?)
        case cloud(fileID: String, remoteRev: String?, remoteModifiedAt: Date?, lastSyncedAt: Date?)
    }

    private(set) var databaseReference: DatabaseReference

    var sortAscending: Bool {
        didSet {
            Self.persistSortAscending(sortAscending)
            updateSearchResults()
        }
    }

    /// The session's own progress. Everyone else reads `state`, so whatever needs `.unlocked` is refused during a key check.
    private var sessionState: State = .locked

    var state: State {
        guard case .unlocked = sessionState, cloudKeyCheck.isBlocking else { return sessionState }
        return .awaitingKeyCheck
    }

    /// Open to its user or waiting for the key check; either way it holds keys and can be locked.
    var holdsOpenDatabase: Bool { sessionState == .unlocked }

    let attachmentPreviewOwnerID = UUID()
    private(set) var lockCycleID = 0
    /// The lock cycle whose biometric auto-unlock has been tried. Observed, so
    /// the opening screen that stands in for the unlock form leaves once the
    /// attempt ends without unlocking.
    private var biometricAutoUnlockAttemptedLockCycle: Int?
    var didManuallyLock = false
    /// Why the session last locked from open; nil before the first unlock and after each one.
    private(set) var lastLockCause: LockCause?

    /// Whether the last lock leaves this database selected on its unlock page,
    /// where biometric auto-unlock can run, rather than closing it to the list.
    var staysSelectedAfterLock: Bool {
        switch lastLockCause {
        case .inactivity, .background: true
        case .manual, .system, nil: false
        }
    }

    private(set) var rootGroup: KPGroup? {
        // A draft's tree takes precedence, so the saved tree changing under
        // one leaves the derived state as it is.
        didSet { if draft == nil { rebuildDerivedState() } else { noteUnchangedDerivedTree() } }
    }
    private(set) var openedFormatVersion: KDBXContainer.FileVersion?
    private(set) var inactivityTimer: Timer?
    private(set) var inactivityTimerInterval: TimeInterval?
    private(set) var inactivityDeadline: Date?
    var searchText = "" {
        didSet {
            resetInactivityTimer()
            updateSearchResults()
        }
    }
    /// Whether the search query is empty after trimming whitespace, matching
    /// how `updateSearchResults()` decides there is nothing to search.
    var isSearchQueryEmpty: Bool {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    let workspace = DatabaseWorkspaceState()
    /// Search Protected Fields: whether search matches a User Name, URL or
    /// Notes the database marks protected. Results show them concealed either way.
    var searchesProtectedFields = SettingsService.searchProtectedFields {
        didSet {
            guard oldValue != searchesProtectedFields else { return }
            rebuildDerivedState()
        }
    }
    var sortOrder: SortOrder {
        didSet {
            Self.persistSortOrder(sortOrder)
            updateSearchResults()
        }
    }
    /// Settings fans this out to every session (`DatabaseSessionStore`).
    var showsPasswordStrengthInLists = SettingsService.showPasswordStrengthInLists

    /// Root tiles the user hid on iPhone and iPad; each stays reachable from
    /// the root's More menu.
    var hiddenVaultTiles: Set<DatabaseCollection> = HiddenVaultTilesStore.load() {
        didSet { HiddenVaultTilesStore.save(hiddenVaultTiles) }
    }

    var visibleVaultTiles: [DatabaseCollection] {
        DatabaseCollection.vaultTiles(hiding: hiddenVaultTiles)
    }

    /// The hidden tiles in tile order.
    var hiddenVaultTilesInOrder: [DatabaseCollection] {
        DatabaseCollection.vaultTiles.filter(hiddenVaultTiles.contains)
    }

    func setVaultTile(_ collection: DatabaseCollection, isVisible: Bool) {
        guard DatabaseCollection.vaultTiles.contains(collection) else { return }
        if isVisible {
            hiddenVaultTiles.remove(collection)
        } else {
            hiddenVaultTiles.insert(collection)
        }
    }

    private(set) var failedAttempts = 0
    private(set) var lockoutUntil: Date?
    private(set) var compositeKey: SymmetricKey?
    private(set) var sessionKey: SymmetricKey? {
        didSet { fieldReferenceResolver = nil }
    }
    /// Key file supplied manually at password unlock. The reference's
    /// association is the usual key-file source, but a manual pick never
    /// persists one, and the session otherwise retains only the derived
    /// composite key — losing the fact that the master key includes a key
    /// file, which "keep current key file" in the rekey flow must preserve.
    private(set) var sessionKeyFileData: Data?
    struct MasterKeyComposition: Equatable {
        let hasPassword: Bool
        let hasKeyFile: Bool
    }
    private(set) var masterKeyComposition: MasterKeyComposition?
    /// The session's composite key includes a YubiKey response. Saving would
    /// rotate the KDF salt and need a fresh response, which is not supported
    /// yet, so such a session is read-only.
    private(set) var sessionUsesHardwareKey = false
    /// The quick-unlock item was written with this session's composite key,
    /// so a save may store its express key: it opens nothing that item
    /// could not already open.
    @ObservationIgnored private var quickUnlockItemHoldsSessionKey = false
    /// A YubiKey challenge is outstanding; the opening screen offers Cancel.
    private(set) var isAwaitingHardwareKey = false
    @ObservationIgnored private var hardwareKeyTask: Task<Data, Error>?
    /// The unlock attempt still running, if any. A lock (including one on
    /// backgrounding) or a newer attempt replaces it, and the superseded
    /// attempt then leaves the state alone (`finishUnlockAttempt`). Separate
    /// from `lockCycleID`, which paces biometric auto-unlock per lock.
    @ObservationIgnored private var activeUnlockAttempt: UUID?
    /// When the app went to the background, on iOS with lock-on-background
    /// off, while `activeUnlockAttempt` was still running. A session that
    /// attempt opens starts out backgrounded, so the return to the foreground
    /// applies the auto-lock timeout as it does for one already unlocked.
    @ObservationIgnored private var unlockAttemptBackgroundedAt: Date?
    var draft: DatabaseDraft? {
        didSet {
            if oldValue == nil, draft == nil { return }
            if skipsNextDraftRebuild {
                skipsNextDraftRebuild = false
                noteUnchangedDerivedTree()
            } else {
                rebuildDerivedState()
            }
        }
    }
    /// Set for one draft assignment that needs no rebuild: a save's own tree
    /// replacing its draft.
    @ObservationIgnored private var skipsNextDraftRebuild = false
    /// The credential store last received this session's draft tree rather
    /// than the saved one, so dropping the draft must republish.
    @ObservationIgnored private var credentialStoreShowsDraft = false
    private(set) var contentRevision = 0
    @ObservationIgnored private var sortedEntryOrders = SortedOrderCache()
    @ObservationIgnored private var sortedGroupOrders = SortedOrderCache()
    @ObservationIgnored private var listPasswordStrengths = PasswordStrengthCache()
    /// Passwords decrypted and rated for list rows, for `ListDisplayCachesTests`.
    @ObservationIgnored private(set) var listPasswordStrengthRatingCount = 0
    /// Decoded custom icons for the list rows; the view layer decodes.
    @ObservationIgnored let customIconImages = CustomIconDecodeCache()
    private(set) var searchResults: [KPEntry] = []
    private(set) var openTimeSHA512: Data?
    private(set) var authenticatedLocalCiphertext: Data?
    @ObservationIgnored private var pendingBookmarkRead: (read: PendingLocalSaveStore.ReadKeyPublication, actionID: UUID, cycle: Int)?
    private(set) var saveError: DatabaseSaveError?
    private(set) var saveConflict: SaveConflict?
    /// Why the last merge attempt wrote nothing, awaiting acknowledgement.
    /// `saveConflict` is deliberately left standing alongside it: dismissing
    /// this hands the user back the Reload / Save-as-Copy options rather than
    /// leaving them at a dead end.
    private(set) var mergeFailure: DatabaseMergeFailure?
    /// Confirmation text for a merge that did write, awaiting acknowledgement.
    private(set) var mergeSummaryMessage: String?
    /// An AutoFill save for this database could not be uploaded because the
    /// cloud copy moved on. Checked at unlock and after a pending merge.
    private(set) var hasPendingUploadConflict = false
    @ObservationIgnored lazy var cloudKeyCheck = CloudKeyCheckViewModel(databaseID: databaseReference.id, session: self)
    private(set) var driveUploadRecoveryIssue: CloudSyncIssue?
    var needsGoogleDriveReconnect: Bool {
        guard databaseReference.cloudProviderKind == .googleDrive,
              let issue = databaseReference.cloudSyncMetadata?.lastSyncIssue else { return false }
        return issue == .notAuthenticated || issue == .writeScopeRequired
    }

    /// The recorded hashes of the conflicted AutoFill saves, refreshed with `hasPendingUploadConflict`.
    private var conflictedPendingUploadSHA512s: Set<Data> = []
    /// The session opened the conflicted AutoFill save itself (the cached copy, offline or signed out),
    /// so its tree holds the change and its next save uploads it.
    var holdsPendingUploadPayload: Bool {
        guard hasPendingUploadConflict, let openTimeSHA512 else { return false }
        return conflictedPendingUploadSHA512s.contains(openTimeSHA512)
    }
    private(set) var pendingUploadMergeFailure: PendingUploadMergeFailure?
    private(set) var isSaving = false {
        didSet {
            guard isSaving == false else { return }
            let waiters = saveCompletionWaiters
            saveCompletionWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }
    /// The last save attempt failed or hit a conflict; a dismissed alert
    /// clears `saveError`, so the review prompt reads this instead.
    @ObservationIgnored private var lastSaveAttemptFailed = false
    /// Sync Now waiting out a save that is still in flight (`waitForInFlightSave`).
    @ObservationIgnored private var saveCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    /// Bumped when a master-key or encryption-settings write fails. Its error goes to
    /// the sheet that asked, not `saveError`, so a close waiting on it reads this.
    @ObservationIgnored private(set) var failedSettingsWriteCount = 0
    private(set) var pendingLockRequest: PendingLockRequest?
    /// Retry Save and Lock is writing before it locks. `pendingLockRequest`
    /// is already cleared, but the lock is still what the user asked for.
    private(set) var isSavingBeforeLock = false
    private(set) var lockRequestCancellationID = 0
    /// Open editors holding fields the draft has not seen. Without this a lock
    /// trigger tears the editor down and drops the typing with no prompt.
    private var unsavedEditorIDs: Set<UUID> = []
    /// Every open editor or picker, unchanged ones too: it was filled from the tree as it was.
    @ObservationIgnored private var openEditorIDs: Set<UUID> = []
    private(set) var cloudSyncProgress: Double?
    /// The open sync whose progress may reach `cloudSyncProgress`. A callback
    /// from a sync running behind an unfinished prompt, or queued after its
    /// sync was applied, carries another ID and is dropped.
    @ObservationIgnored private var visibleCloudSyncProgressID: UUID?
    private(set) var cloudSyncBannerText: String?
    /// The open used the cached copy without checking the cloud (manual sync
    /// policy), and no Sync Now has reached the provider since.
    private(set) var isCloudRefreshPending = false
    /// Whether the open's sync reached the provider, for the opening steps.
    private(set) var openingSyncReachedCloud = false
    private(set) var isSyncingCloud = false
    /// A conflict reload or Sync Now is replacing the open tree. `state` reads
    /// `.unlocking` so the workspace is torn down, but the session is still
    /// open and lock triggers must still reach it.
    private var isReplacingOpenDatabase = false
    private(set) var cloudSyncOutcome: CloudSyncOutcome?
    /// The cached copy is open because the provider refused the saved sign-in
    /// (or there is none), so only signing in again can refresh it.
    var cloudSyncNeedsReconnect: Bool {
        Self.isCloudReconnectMessage(cloudSyncBannerText)
    }

    private static func isCloudReconnectMessage(_ message: String?) -> Bool {
        switch message {
        case CloudSyncResolution.disconnectedCachedBannerMessage?,
             CloudSyncIssue.notAuthenticated.localizedDescription?,
             CloudSyncIssue.writeScopeRequired.localizedDescription?:
            true
        default:
            false
        }
    }
    /// Changes saved through AutoFill that have not reached the cloud yet, as
    /// of the last open or Sync Now.
    private(set) var hasPendingCloudUploads = false
    /// Hands Sync Now's upload of queued AutoFill changes to the database
    /// list's drainer, the only uploader. Installed by `DatabaseSessionStore`.
    @ObservationIgnored var pendingUploadDrain: (@MainActor (DatabaseReference) async -> Void)?
    @ObservationIgnored private var isAdoptingChangedCloudCache = false
    /// A changed cache reported while one was being adopted is looked at again.
    @ObservationIgnored private var adoptsCloudCacheAgain: CloudCacheChange?
    /// The newer cloud copy this session could not open by itself.
    private var waitingCloudUpdate: WaitingCloudUpdate?
    /// The last time a newer cloud copy replaced the open tree in place.
    private(set) var appliedCloudUpdate: AppliedCloudUpdate?
    private(set) var unlockStatusMessage: String
    private var entryIndex: [UUID: KPEntry] = [:]
    /// Built on first use over `currentRootGroup` + `sessionKey`; dropped with
    /// `entryIndex` (`rebuildDerivedState`) and whenever the session key changes.
    @ObservationIgnored private var fieldReferenceResolver: FieldReferenceResolver?
    private var groupIndex: [UUID: KPGroup] = [:]
    private var groupEntryCounts: [UUID: Int] = [:]
    private var searchIndex = EntrySearchIndex(includesProtectedFields: true)
    /// Every entry outside the recycle bin, in tree order. Unlike
    /// `searchIndex` it keeps entries in groups hidden from search.
    private var liveEntries: [KPEntry] = []
    /// Groups below the visible root, outside the recycle bin.
    private var liveGroupCount = 0
    /// Live (non-recycled) entries carrying each distinct tag, in tree order.
    /// Tag identity is exact-string, so `Work` and `work` are separate keys.
    private var tagEntryIDs: [String: [UUID]] = [:]
    /// The tags an entry stored directly in each group inherits: every ancestor
    /// group's tags, root-most first, then the group's own. Kept per group
    /// rather than per entry because inheritance resolves once per group; a
    /// group whose branch carries no tags is simply absent.
    private var groupInheritedTags: [UUID: [String]] = [:]
    /// The group each entry currently sits in, so an entry's inherited tags
    /// resolve without walking the tree a second time.
    private var entryParentGroupIDs: [UUID: UUID] = [:]
    /// Ancestor groups below the visible root per entry, outermost first.
    /// Entries sitting directly under the visible root are absent.
    private var entryFolderPaths: [UUID: [FolderPathGroup]] = [:]
    private var recycleBinEntryIDs: Set<UUID> = []
    private var recycleBinGroupIDs: Set<UUID> = []
    /// Groups whose resolved `<EnableSearching>` is false, including the ones
    /// that only inherit it from an ancestor. Skipped by AutoFill and the
    /// in-app search; still shown when browsing.
    private var autoFillExcludedGroupIDs: Set<UUID> = []
    private var lastSharedCacheRefreshFingerprint: SharedCacheRefreshFingerprint?
    private var isRefreshingSharedCache = false
    private var lastSharedCacheRefreshAt: Date?
    private var unlockedMeta: KPMeta?
    /// Decoded inner-header binary pool for the currently unlocked database.
    /// Cleared on lock; attachments are resolved against it lazily.
    private(set) var binaryPool: BinaryPool?
    private let cloudSyncOperation: CloudSyncOperation
    private let cloudMetadataWriteIO: DurableFileWriteIO
    private let cloudRefreshOperation: CloudSyncOperation
    private let localDatabaseReadOperation: LocalDatabaseReadOperation
    private let localSaveOperation: LocalSaveOperation
    private let pendingLocalStorageIO: PendingLocalSaveStore.StorageIO
    private let keyCommitPublicationIO: DatabaseListStore.KeyCommitPublicationIO
    private let localReadPublicationIO: DatabaseListStore.KeyCommitPublicationIO
    private let localReadPublicationTimeout: Duration
    private let keyCommitPublicationTimeout: Duration
    private struct PendingCloudRekey {
        let ticket: CloudDatabaseSaver.RekeyTicket
        let actionID: UUID
        let cycle: Int
        let original: DatabaseReference
        let baselineSHA: Data
        let change: PendingUploadQueue.KeyChange
        let key: SymmetricKey
        let keyFileData: Data?
        let hadStoredKey: Bool
        var publicationStarted = false
    }
    private var pendingCloudRekey: PendingCloudRekey?
    private var keyCommitPublicationActionID: UUID? {
        didSet {
            if let pendingCloudRekey, pendingCloudRekey.actionID != keyCommitPublicationActionID {
                keyCommitPublicationPermit?.close()
                self.pendingCloudRekey = nil
            }
        }
    }
    private var keyCommitPublicationPermit: DatabaseListStore.KeyCommitPublicationPermit?
    @ObservationIgnored private var activeCloudMergeContext: CloudDatabaseSaver.MergeContext?
    private let cloudSaveOperation: CloudSaveOperation
    private let conflictCopyEncryptionOperation: ConflictCopyEncryptionOperation
    private let localConflictCopyOperation: LocalConflictCopyOperation
    private let cloudConflictCopyOperation: CloudConflictCopyOperation
    private let reloadOperation: ReloadOperation
    private let biometricCompositeKeyOperation: BiometricCompositeKeyOperation
    private let localPublicationFailure: @Sendable (String, Error) -> Void
    private let quickUnlockKeyPersistOperation: QuickUnlockKeyPersistOperation
    private let localReadKeyPersistOperation: LocalReadKeyPersistOperation
    private let expressUnlockKeySaveOperation: ExpressUnlockKeySaveOperation
    private let pendingUploadMarkerCheck: PendingUploadMarkerCheck
    private let pendingUploadRecovery: PendingUploadRecovery.Environment
    private let storedKeyPresenceCheck: StoredKeyPresenceCheck
    private let storedKeyStoreOperation: StoredKeyStoreOperation
    private let storedKeyDeleteOperation: StoredKeyDeleteOperation
    private let deviceOwnerAuthAvailabilityCheck: DeviceOwnerAuthAvailabilityCheck
    private let quickUnlockAvailabilityCheck: QuickUnlockAvailabilityCheck
    /// The device-owner gate for revealing and copying this session's
    /// protected values, with its recent-authentication grace period.
    let secretAccess: SecretAccessGate
    private let hardwareKeyResponseOperation: HardwareKeyResponseOperation
    private let hardwareKeyTransportsProvider: HardwareKeyTransportsProvider
    private let importStagingOperation: ImportStagingOperation
    private let conflictCopyDateProvider: @Sendable () -> Date
    private let nowProvider: @Sendable () -> Date
    private var backgroundEnteredAt: Date?

    init(
        databaseReference: DatabaseReference,
        cloudMetadataWriteIO: DurableFileWriteIO = .init(),
        cloudSyncOperation: @escaping CloudSyncOperation = { reference, progress in
            try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                progress: progress
            )
        },
        cloudRefreshOperation: @escaping CloudSyncOperation = { reference, progress in
            try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                honorsManualSyncPolicy: false,
                progress: progress
            )
        },
        localDatabaseReadOperation: @escaping LocalDatabaseReadOperation = { reference in
            try await DatabaseViewModel.readLocalDatabase(reference: reference)
        },
        localPublicationFailure: @escaping @Sendable (String, Error) -> Void = { _, _ in },
        pendingLocalStorageIO: PendingLocalSaveStore.StorageIO = .init(),
        localReadPublicationIO: DatabaseListStore.KeyCommitPublicationIO = .init(),
        localReadPublicationTimeout: Duration = .seconds(10),
        keyCommitPublicationIO: DatabaseListStore.KeyCommitPublicationIO = .init(),
        keyCommitPublicationTimeout: Duration = .seconds(10),
        localSaveOperation: @escaping LocalSaveOperation = { draft, reference, compositeKey, openTimeSHA512, reconciledRemoteSHA512, newCompositeKey, encryptionSettings in
            try await LocalDatabaseSaver.save(
                draft: draft,
                reference: reference,
                compositeKey: compositeKey,
                openTimeSHA512: openTimeSHA512,
                reconciledRemoteSHA512: reconciledRemoteSHA512,
                kdfPolicy: .mainApp,
                newCompositeKey: newCompositeKey,
                encryptionSettings: encryptionSettings
            )
        },
        cloudSaveOperation: @escaping CloudSaveOperation = { draft, reference, compositeKey, openTimeSHA512, reconciledRemoteSHA512, expectedRev, newCompositeKey, encryptionSettings in
            try await CloudDatabaseSaver.save(
                draft: draft,
                reference: reference,
                compositeKey: compositeKey,
                openTimeSHA512: openTimeSHA512,
                reconciledRemoteSHA512: reconciledRemoteSHA512,
                expectedRev: expectedRev,
                kdfPolicy: .mainApp,
                newCompositeKey: newCompositeKey,
                encryptionSettings: encryptionSettings
            )
        },
        conflictCopyEncryptionOperation: @escaping ConflictCopyEncryptionOperation = { draft, compositeKey, sourceData in
            try await DatabaseViewModel.encryptConflictCopy(
                draft: draft,
                compositeKey: compositeKey,
                sourceData: sourceData
            )
        },
        localConflictCopyOperation: @escaping LocalConflictCopyOperation = { reference, filename, bytes in
            try await DatabaseViewModel.writeConflictCopyLocally(
                reference: reference,
                filename: filename,
                bytes: bytes
            )
        },
        cloudConflictCopyOperation: @escaping CloudConflictCopyOperation = { reference, fileID, bytes, batchID in
            try await DatabaseViewModel.writeConflictCopyToCloud(
                reference: reference,
                fileID: fileID,
                bytes: bytes,
                batchID: batchID
            )
        },
        reloadOperation: @escaping ReloadOperation = { reference, compositeKey in
            try await DatabaseViewModel.reloadDatabase(
                reference: reference,
                compositeKey: compositeKey
            )
        },
        biometricCompositeKeyOperation: @escaping BiometricCompositeKeyOperation = { reference, reason in
            let context = try await BiometricService.authenticate(
                reason: reason,
                policy: BiometricService.quickUnlockPolicy
            )
            return try QuickUnlockKeychain.retrieve(for: reference, context: context)
        },
        localReadKeyPersistOperation: @escaping LocalReadKeyPersistOperation = { keys, reference, entered in
            QuickUnlockKeychain.persistKeychainItems(keys, for: reference, masterKeyEntered: entered) == .stored
        },
        quickUnlockKeyPersistOperation: @escaping QuickUnlockKeyPersistOperation = { keys, reference, masterKeyEntered in
            return QuickUnlockKeychain.persistKeychainItems(keys, for: reference, masterKeyEntered: masterKeyEntered) == .stored
        },
        expressUnlockKeySaveOperation: @escaping ExpressUnlockKeySaveOperation = { key, reference in
            QuickUnlockKeychain.replaceExpressKey(with: key, for: reference)
        },
        pendingUploadMarkerCheck: @escaping PendingUploadMarkerCheck = { reference in
            PendingUploadQueue.listMarkers(for: reference.id).isEmpty == false
        },
        pendingUploadRecovery: PendingUploadRecovery.Environment = .live,
        storedKeyPresenceCheck: @escaping StoredKeyPresenceCheck = { reference in
            KeychainService.hasStoredKey(for: reference.id, legacyFilename: reference.legacyKeychainFilename)
        },
        storedKeyStoreOperation: @escaping StoredKeyStoreOperation = { compositeKey, reference in
            try KeychainService.storeCompositeKey(compositeKey, for: reference.id)
        },
        storedKeyDeleteOperation: @escaping StoredKeyDeleteOperation = { reference in
            KeychainService.deleteCompositeKey(for: reference.id)
        },
        deviceOwnerAuthAvailabilityCheck: @escaping DeviceOwnerAuthAvailabilityCheck = {
            BiometricService.canAuthenticateDeviceOwner
        },
        quickUnlockAvailabilityCheck: @escaping QuickUnlockAvailabilityCheck = {
            BiometricService.isQuickUnlockAvailable
        },
        secretAccess: SecretAccessGate = SecretAccessGate(),
        hardwareKeyResponseOperation: @escaping HardwareKeyResponseOperation = { challenge, configuration in
            try await HardwareKeyService.response(to: challenge, using: configuration)
        },
        hardwareKeyTransportsProvider: @escaping HardwareKeyTransportsProvider = {
            HardwareKeyService.availableTransports
        },
        importStagingOperation: @escaping ImportStagingOperation = DatabaseViewModel.stageImportedEntries,
        conflictCopyDateProvider: @escaping @Sendable () -> Date = { .now },
        nowProvider: @escaping @Sendable () -> Date = { .now }
    ) {
        self.databaseReference = databaseReference
        sortOrder = Self.savedSortOrder()
        sortAscending = Self.savedSortAscending()
        unlockStatusMessage = databaseReference.isCloudBacked
            ? DatabaseViewModel.syncStatusMessage(for: databaseReference)
            : Self.decryptingStatusMessage
        self.cloudMetadataWriteIO = cloudMetadataWriteIO
        self.cloudSyncOperation = cloudSyncOperation
        self.cloudRefreshOperation = cloudRefreshOperation
        self.localDatabaseReadOperation = localDatabaseReadOperation
        self.localPublicationFailure = localPublicationFailure
        self.localSaveOperation = localSaveOperation
        self.pendingLocalStorageIO = pendingLocalStorageIO
        self.keyCommitPublicationIO = keyCommitPublicationIO
        self.localReadPublicationIO = localReadPublicationIO
        self.localReadPublicationTimeout = localReadPublicationTimeout
        self.keyCommitPublicationTimeout = keyCommitPublicationTimeout
        self.cloudSaveOperation = cloudSaveOperation
        self.conflictCopyEncryptionOperation = conflictCopyEncryptionOperation
        self.localConflictCopyOperation = localConflictCopyOperation
        self.cloudConflictCopyOperation = cloudConflictCopyOperation
        self.reloadOperation = reloadOperation
        self.biometricCompositeKeyOperation = biometricCompositeKeyOperation
        self.quickUnlockKeyPersistOperation = quickUnlockKeyPersistOperation
        self.localReadKeyPersistOperation = localReadKeyPersistOperation
        self.expressUnlockKeySaveOperation = expressUnlockKeySaveOperation
        self.pendingUploadMarkerCheck = pendingUploadMarkerCheck
        self.pendingUploadRecovery = pendingUploadRecovery
        self.storedKeyPresenceCheck = storedKeyPresenceCheck
        self.storedKeyStoreOperation = storedKeyStoreOperation
        self.storedKeyDeleteOperation = storedKeyDeleteOperation
        self.deviceOwnerAuthAvailabilityCheck = deviceOwnerAuthAvailabilityCheck
        self.quickUnlockAvailabilityCheck = quickUnlockAvailabilityCheck
        self.secretAccess = secretAccess
        self.hardwareKeyResponseOperation = hardwareKeyResponseOperation
        self.hardwareKeyTransportsProvider = hardwareKeyTransportsProvider
        self.importStagingOperation = importStagingOperation
        self.conflictCopyDateProvider = conflictCopyDateProvider
        self.nowProvider = nowProvider
        workspace.onInteraction = { [weak self] in self?.resetInactivityTimer() }
    }

    convenience init(createdDatabase: CreatedDatabase, localSaveOperation: @escaping LocalSaveOperation = { draft, reference, key, sha, reconciled, newKey, settings in
        try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key, openTimeSHA512: sha,
            reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp, newCompositeKey: newKey, encryptionSettings: settings)
    }) {
        self.init(databaseReference: createdDatabase.reference, localSaveOperation: localSaveOperation)
        finalizeSuccessfulUnlock(
            payload: UnlockPayload(
                rootGroup: createdDatabase.rootGroup,
                meta: createdDatabase.meta,
                formatVersion: createdDatabase.formatVersion,
                openTimeSHA512: createdDatabase.openTimeSHA512,
                binaryPool: BinaryPool(rawFields: []),
                encryptedSnapshot: createdDatabase.encryptedSnapshot
            ),
            compositeKey: createdDatabase.compositeKey,
            quickLaunchKey: createdDatabase.compositeKey,
            usesHardwareKey: false,
            sessionKey: createdDatabase.sessionKey,
            masterKeyEntered: true
        )
        if createdDatabase.reference.isCloudBacked {
            let actionID = UUID()
            let cycle = lockCycleID
            keyCommitPublicationActionID = actionID
            let keys = QuickUnlockKeys(storedKey: createdDatabase.compositeKey)
            Task { _ = await publishReadKeys(nil, keys: keys, masterKeyEntered: true, actionID: actionID, expectedCycle: cycle) }
        }
    }

    /// Where an unlock in progress is, for the opening screen's steps. A cloud
    /// database syncs first; a hardware key prompt belongs to decrypting.
    enum OpeningStep: Equatable {
        case syncing
        case decrypting
    }

    var openingStep: OpeningStep {
        guard databaseReference.isCloudBacked,
              isAwaitingHardwareKey == false,
              unlockStatusMessage != Self.decryptingStatusMessage else {
            return .decrypting
        }
        return .syncing
    }

    var databaseDisplayName: String {
        databaseReference.displayName
    }

    var databaseFilename: String {
        databaseReference.filename
    }

    var isReadOnly: Bool {
        databaseReference.isReadOnly || openedFormatVersion?.requiresReadOnlyMode == true || sessionUsesHardwareKey
            || cloudKeyCheck.isPending
    }

    var isFormatReadOnly: Bool {
        openedFormatVersion?.requiresReadOnlyMode == true
    }

    /// Why editing is off, for the toolbar's read-only explanation.
    var readOnlyExplanation: String {
        if cloudKeyCheck.isPending { return cloudKeyCheck.noticeText }
        if isFormatReadOnly {
            return String(localized: "Legacy KDBX 3.1 databases can be opened, but KeeForge intentionally keeps them read-only.")
        }
        if sessionUsesHardwareKey {
            return String(localized: "Databases unlocked with a YubiKey open read-only for now. Saving them is not supported yet.")
        }
        return String(localized: "You can still open this database, but create, edit, and delete actions stay blocked until you turn editing back on.")
    }

    var hardwareKey: HardwareKeyConfiguration? {
        databaseReference.hardwareKey
    }

    /// Ways this device can reach a YubiKey. Empty on the Mac, where the
    /// hardware-key option is not offered at all.
    var availableHardwareKeyTransports: [HardwareKeyConfiguration.Transport] {
        hardwareKeyTransportsProvider()
    }

    func setHardwareKey(_ hardwareKey: HardwareKeyConfiguration?) async -> DatabaseListStore.HardwarePreferenceOutcome {
        let observed = databaseReference
        let outcome = await Task.detached { DatabaseListStore.setHardwareKey(hardwareKey, for: observed) }.value
        if databaseReference == observed { refreshDatabaseReference() }
        return outcome
    }

    func cancelHardwareKeyRequest() {
        hardwareKeyTask?.cancel()
    }

    /// An open is running that `cancelUnlockAttempt` would end; a reload or
    /// Sync Now replacing the open tree is not one.
    var canCancelUnlockAttempt: Bool {
        sessionState == .unlocking && isReplacingOpenDatabase == false && activeUnlockAttempt != nil
    }

    /// Ends the open in progress (cloud read, KDF, biometric prompt or its
    /// prefetch) as a manual lock; the attempt's late result is dropped.
    @discardableResult
    func cancelUnlockAttempt() -> Bool {
        guard canCancelUnlockAttempt else { return false }
        lock(manuallyTriggered: true)
        return true
    }

    var isDirty: Bool {
        draft?.isDirty ?? false
    }

    var currentRootGroup: KPGroup? {
        draft?.rootGroup ?? rootGroup
    }

    /// `Meta` as the UI has to see it, the draft's taking precedence — the
    /// counterpart of `currentRootGroup`, and for the same reason.
    ///
    /// `unlockedMeta` is only refreshed by a *successful* save. Reading it
    /// directly means a save that fails — offline, conflicted — leaves a custom
    /// icon that is in the draft unresolvable: the entry falls back to a
    /// standard icon and the picker omits the image, so a download that worked
    /// looks like one that did nothing.
    var currentMeta: KPMeta? {
        draft?.meta ?? unlockedMeta
    }

    var visibleRootGroup: KPGroup? {
        guard let visibleRootGroupID else { return nil }
        return group(withID: visibleRootGroupID)
    }

    /// The group ID to display at the top level of the navigation stack.
    /// KDBX files wrap all content in a single root `<Group>`, so the parser's
    /// synthetic wrapper has one child — the actual visible root. Show that
    /// child's contents directly, skipping the wrapper level.
    var visibleRootGroupID: UUID? {
        currentRootGroup.map(Self.visibleRootGroupID(of:))
    }

    /// The group the workspace selects and creates in when nothing else is
    /// chosen. The Mac sidebar shows the Recycle Bin as its own row, so there a
    /// wrapper whose only child is the bin stays the root.
    var workspaceRootGroupID: UUID? {
        #if os(macOS)
        guard let visibleRootGroupID, visibleRootGroupID == currentRootGroup?.recycleBinUUID else { return visibleRootGroupID }
        return currentRootGroup?.id
        #else
        visibleRootGroupID
        #endif
    }

    /// The parser's wrapper: the writer keeps only its children, so its own
    /// fields cannot persist.
    func isSyntheticRootGroup(groupID: UUID) -> Bool {
        groupID == currentRootGroup?.id
    }

    var hasSavedFile: Bool {
        databaseReference.isCloudBacked ||
        databaseReference.bookmarkData != nil ||
        DatabaseListStore.cachedDatabaseURL(for: databaseReference) != nil
    }

    var openFailure: DatabaseOpenFailure? {
        guard case .error(let failure) = sessionState else { return nil }
        return failure
    }

    /// One-tap cleanup offered only for a Documents-resident database whose
    /// file is genuinely gone from the Documents folder (Finder delete);
    /// every other open failure keeps the standard recovery actions.
    /// Evaluated once when the open failure is recorded — not per render —
    /// and cleared whenever the failure is; `removeMissingDocumentsDatabase`
    /// re-verifies before acting, so a file restored while the failure screen
    /// is up is still safe.
    private(set) var canRemoveMissingDocumentsFile = false

    /// Same cleanup as a manual list removal: cached copy, backups, Keychain
    /// key, pending-upload markers, and AutoFill identities all go with it.
    /// No-op when the file reappeared since the failure was recorded.
    @discardableResult
    func removeMissingDocumentsDatabase() async -> DatabaseListStore.RemovalOutcome? {
        let observed = databaseReference
        let outcome = await Task.detached { () -> DatabaseListStore.RemovalOutcome? in
            guard DatabaseListStore.isDocumentsFileMissing(for: observed) else { return nil }
            return DatabaseListStore.remove(observed: observed)
        }.value
        if outcome == nil && databaseReference == observed { canRemoveMissingDocumentsFile = false }
        return outcome
    }

    /// Whether the failure screen may offer to relink this database to a file
    /// the user picks. Read timeouts are left out: the server is unreachable,
    /// and a different file would not bring it back. After a relink that has
    /// not unlocked yet, every other failure qualifies, since a wrong pick
    /// reads as a wrong password or a format error.
    var canRelinkDatabaseFile: Bool {
        guard let failure = openFailure,
              databaseReference.isCloudBacked == false,
              databaseReference.bookmarkData != nil,
              failure.errorCode != "file.read_timeout" else {
            return false
        }
        return databaseReference.hasUnverifiedRelink
            || Self.relinkableFailureCodes.contains(failure.errorCode)
    }

    private static let relinkableFailureCodes: Set<String> = [
        "file.not_found",
        "file.in_recently_deleted",
        "file.permission_denied",
        "file.read_failed",
    ]

    /// Relinks this database to `url` and returns to the unlock form, so the
    /// next unlock reads the picked file under the same reference.
    func relinkDatabaseFile(to url: URL) throws {
        guard canRelinkDatabaseFile else { return }
        guard let relinkedReference = try DatabaseListStore.relinkLocalDatabase(
                observed: databaseReference,
                to: url
              ) else {
            throw DatabaseListStore.RegistryWriteError.unavailable
        }
        databaseReference = relinkedReference
        canRemoveMissingDocumentsFile = false
        sessionState = .locked
    }

    /// Leaves an open failure for the unlock form, so the next attempt starts there.
    func dismissOpenFailure() {
        guard openFailure != nil else { return }
        canRemoveMissingDocumentsFile = false
        sessionState = .locked
    }

    private func evaluateMissingDocumentsFileRemoval(for failure: DatabaseOpenFailure) -> Bool {
        guard failure.errorCode == "file.not_found" || failure.errorCode == "file.in_recently_deleted",
              databaseReference.isDocumentsResident else {
            return false
        }
        return DatabaseListStore.isDocumentsFileMissing(for: databaseReference)
    }

    /// On the native Mac app the stored key also opens with an authorized
    /// Apple Watch (`BiometricService.quickUnlockPolicy`).
    var biometricUnlockAvailability: BiometricUnlockAvailability {
        guard QuickUnlockKeychain.isMasterKeyDue(for: databaseReference.id) == false,
              storedKeyPresenceCheck(databaseReference) else { return .none }
        return quickUnlockAvailabilityCheck() ? .available : .unavailableWithStoredKey
    }

    /// Named for its iOS meaning; see `biometricUnlockAvailability`.
    var canUseBiometrics: Bool {
        biometricUnlockAvailability == .available
    }

    /// Whether this session should open itself with biometrics instead of
    /// showing the unlock form. Always false where `BiometricAutoUnlockPolicy`
    /// disallows lifecycle prompts; the attempt itself additionally requires a
    /// foreground-active scene on iOS or a foreground key window on Mac.
    var isEligibleForBiometricAutoUnlock: Bool {
        guard BiometricAutoUnlockPolicy.allowsAutomaticUnlock else { return false }
        guard SettingsService.autoUnlockWithFaceID else { return false }
        // The setting is offered only with Face ID or Touch ID, so an
        // Apple Watch alone never prompts on its own.
        guard BiometricService.isAvailable else { return false }
        guard hasSavedFile else { return false }
        guard canUseBiometrics else { return false }
        guard didManuallyLock == false else { return false }
        guard case .locked = sessionState else { return false }
        return true
    }

    var hasAttemptedBiometricAutoUnlockThisLockCycle: Bool {
        biometricAutoUnlockAttemptedLockCycle == lockCycleID
    }

    /// Whether the locked database should show the opening screen instead of
    /// the unlock form: its auto-unlock is due and has not been tried yet. A
    /// cancelled or failed prompt ends it, so the unlock form takes over.
    var isAwaitingBiometricAutoUnlock: Bool {
        isEligibleForBiometricAutoUnlock && hasAttemptedBiometricAutoUnlockThisLockCycle == false
    }

    /// Takes this lock cycle's one auto-unlock attempt. Returns false when it
    /// was already taken.
    func claimBiometricAutoUnlockAttempt() -> Bool {
        guard hasAttemptedBiometricAutoUnlockThisLockCycle == false else { return false }
        biometricAutoUnlockAttemptedLockCycle = lockCycleID
        return true
    }

    /// Gives the attempt back when no prompt could be shown.
    func releaseBiometricAutoUnlockAttempt() {
        biometricAutoUnlockAttemptedLockCycle = nil
    }

    var biometricLabel: String {
        #if os(macOS)
        switch (BiometricService.availableType, BiometricService.isCompanionAvailable) {
        case (.touchID, true): return String(localized: "Unlock with Touch ID or Apple Watch")
        case (.none, true): return String(localized: "Unlock with Apple Watch")
        default: break
        }
        #endif
        switch BiometricService.availableType {
        case .faceID: return String(localized: "Unlock with Face ID")
        case .touchID: return String(localized: "Unlock with Touch ID")
        case .none: return String(localized: "Biometric unlock")
        }
    }

    var biometricIcon: String {
        #if os(macOS)
        if BiometricService.availableType == .none, BiometricService.isCompanionAvailable {
            return "applewatch"
        }
        #endif
        switch BiometricService.availableType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .none: return "lock.fill"
        }
    }

    /// Lockout delay in seconds: 0, 0, 0, 2, 4, 8, 16, 30, 30, 30...
    private var lockoutDelay: TimeInterval {
        guard failedAttempts >= 3 else { return 0 }
        return min(30, pow(2, Double(failedAttempts - 2)))
    }

    /// Whether this attempt unlocked the database; false when it failed or another attempt or a lock superseded it.
    @discardableResult
    func unlock(password: String, keyFileData: Data? = nil) async -> Bool {
        let failedAttemptsBeforeAttempt = failedAttempts
        if let until = lockoutUntil, Date.now < until {
            let seconds = Int(ceil(until.timeIntervalSinceNow))
            let diagnostics = makeUnlockDiagnostics(
                unlockMethod: .password,
                passwordSupplied: password.isEmpty == false,
                keyFileSupplied: keyFileData != nil,
                failedAttemptsBeforeAttempt: failedAttemptsBeforeAttempt,
                encryptedData: nil,
                cloudSyncStatus: nil
            )
            canRemoveMissingDocumentsFile = false
            sessionState = .error(lockoutFailure(seconds: seconds, diagnostics: diagnostics))
            return false
        }

        let attempt = prepareForUnlock()
        // Rebuilt on the main actor instead if the setting changes before the tree is applied.
        let includesProtectedFields = searchesProtectedFields

        var encryptedData: Data?
        var cloudSyncStatus: CloudSyncResolution.Status?
        var cachePublication: Task<Void, Never>?
        var cloudReadReference: PendingCloudReadReference?

        do {
            let readResult = try await readDatabaseData(attempt: attempt)
            let data = readResult.data
            encryptedData = data
            cloudSyncStatus = readResult.cloudSyncStatus
            cloudReadReference = readResult.cloudReference
            cachePublication = startLocalCachePublication(data, sha512: readResult.sha512, lease: readResult.cacheLease)

            let hardwareKey = databaseReference.hardwareKey
            let compositeKey: SymmetricKey
            let quickLaunchKey: SymmetricKey
            if let hardwareKey {
                let preKey = try KDBXCrypto.preKey(password: password, keyFileData: keyFileData)
                compositeKey = try await hardwareKeyCompositeKey(
                    preKey: preKey,
                    databaseData: data,
                    configuration: hardwareKey,
                    attempt: attempt
                )
                quickLaunchKey = preKey
            } else {
                compositeKey = try KDBXCrypto.compositeKey(password: password, keyFileData: keyFileData)
                quickLaunchKey = compositeKey
            }
            let sessionKey = SymmetricKey(size: .bits256)

            let unlockPayload = try await Self.openForUnlock(
                data: data,
                sha512: readResult.sha512,
                compositeKey: compositeKey,
                sessionKey: sessionKey,
                expressKey: nil,
                usesHardwareKey: hardwareKey != nil,
                includesProtectedFields: includesProtectedFields
            )
            await cachePublication?.value
            try await applyCloudReadReference(cloudReadReference)

            guard finishUnlockAttempt(attempt) else { return false }
            let readCycle = lockCycleID
            sessionKeyFileData = keyFileData
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = attempt
            finalizeSuccessfulUnlock(
                payload: unlockPayload,
                compositeKey: compositeKey,
                quickLaunchKey: quickLaunchKey,
                usesHardwareKey: hardwareKey != nil,
                sessionKey: sessionKey,
                masterKeyEntered: true, localRead: readResult.readProof
            )
            // A YubiKey response is part of the key but not of this summary.
            masterKeyComposition = hardwareKey == nil
                ? MasterKeyComposition(hasPassword: !password.isEmpty, hasKeyFile: keyFileData != nil) : nil
            let completed = await publishReadKeys(readResult.readProof,
                keys: QuickUnlockKeys(storedKey: quickLaunchKey, expressKey: hardwareKey == nil ? unlockPayload.expressKey : nil),
                masterKeyEntered: true, actionID: attempt, expectedCycle: readCycle)
            guard readCycle == lockCycleID, case .unlocked = sessionState,
                  keyCommitPublicationActionID == attempt else { return true }
            if completed { await mergePendingLocalSaves() }
            return true
        } catch {
            await cachePublication?.value
            try? await applyCloudReadReference(cloudReadReference)
            guard finishUnlockAttempt(attempt) else { return false }
            let diagnostics = makeUnlockDiagnostics(
                unlockMethod: .password,
                passwordSupplied: password.isEmpty == false,
                keyFileSupplied: keyFileData != nil,
                failedAttemptsBeforeAttempt: failedAttemptsBeforeAttempt,
                encryptedData: encryptedData,
                cloudSyncStatus: cloudSyncStatus
            )
            handleUnlockFailure(error, diagnostics: diagnostics)
            return false
        }
    }

    @discardableResult
    func unlockWithBiometrics() async -> BiometricUnlockOutcome {
        // The password interval ran out since the unlock form was shown.
        guard QuickUnlockKeychain.expireIfDue(databaseReference) == false else { return .passwordFallback }
        let failedAttemptsBeforeAttempt = failedAttempts
        let attempt = prepareForUnlock()
        // Rebuilt on the main actor instead if the setting changes before the tree is applied.
        let includesProtectedFields = searchesProtectedFields

        var encryptedData: Data?
        var cloudSyncStatus: CloudSyncResolution.Status?
        var cachePublication: Task<Void, Never>?
        var cloudReadReference: PendingCloudReadReference?

        do {
            let hardwareKey = databaseReference.hardwareKey
            // The cloud round trip needs no key, so it overlaps the prompt. A
            // failed prompt cancels it without waiting for it: a provider that
            // is offline or slow to honor the cancel would otherwise hold the
            // unlock screen until its request times out.
            let prefetchProgressID = UUID()
            let prefetch = Task { try await self.prefetchCloudCopyForOpen(progressID: prefetchProgressID) }
            let quickUnlockKeys: QuickUnlockKeys
            do {
                quickUnlockKeys = try await biometricCompositeKeyOperation(
                    databaseReference,
                    String(localized: "Unlock your password database")
                )
            } catch {
                prefetch.cancel()
                throw error
            }
            guard activeUnlockAttempt == attempt else {
                prefetch.cancel()
                throw CancellationError()
            }
            visibleCloudSyncProgressID = prefetchProgressID
            let storedKey = quickUnlockKeys.storedKey
            let readResult = try await readDatabaseData(
                attempt: attempt,
                prefetchedCloudResolution: try await withTaskCancellationHandler {
                    try await prefetch.value
                } onCancel: {
                    prefetch.cancel()
                }
            )
            let data = readResult.data
            encryptedData = data
            cloudSyncStatus = readResult.cloudSyncStatus
            cloudReadReference = readResult.cloudReference
            cachePublication = startLocalCachePublication(data, sha512: readResult.sha512, lease: readResult.cacheLease)
            let compositeKey = if let hardwareKey {
                try await hardwareKeyCompositeKey(
                    preKey: storedKey,
                    databaseData: data,
                    configuration: hardwareKey,
                    attempt: attempt
                )
            } else {
                storedKey
            }
            let sessionKey = SymmetricKey(size: .bits256)

            let unlockPayload = try await Self.openForUnlock(
                data: data,
                sha512: readResult.sha512,
                compositeKey: compositeKey,
                sessionKey: sessionKey,
                expressKey: quickUnlockKeys.expressKey,
                usesHardwareKey: hardwareKey != nil,
                includesProtectedFields: includesProtectedFields
            )
            await cachePublication?.value
            try await applyCloudReadReference(cloudReadReference)

            // A superseded attempt unlocked nothing; the lock that ended it
            // owns the screen.
            guard finishUnlockAttempt(attempt) else { return .failed }
            let readCycle = lockCycleID
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = attempt
            finalizeSuccessfulUnlock(
                payload: unlockPayload,
                compositeKey: compositeKey,
                quickLaunchKey: storedKey,
                usesHardwareKey: hardwareKey != nil,
                sessionKey: sessionKey,
                masterKeyEntered: false, localRead: readResult.readProof
            )
            let completed = await publishReadKeys(readResult.readProof,
                keys: QuickUnlockKeys(storedKey: storedKey, expressKey: hardwareKey == nil ? unlockPayload.expressKey : nil),
                masterKeyEntered: false, usedCachedExpressKey: hardwareKey == nil && unlockPayload.usedCachedExpressKey,
                actionID: attempt, expectedCycle: readCycle)
            guard readCycle == lockCycleID, case .unlocked = sessionState,
                  keyCommitPublicationActionID == attempt else { return .failed }
            if completed { await mergePendingLocalSaves() }
            return .unlocked
        } catch {
            await cachePublication?.value
            try? await applyCloudReadReference(cloudReadReference)
            guard finishUnlockAttempt(attempt) else { return .failed }
            if let outcome = Self.biometricOutcomeLeavingDatabaseLocked(for: error) {
                canRemoveMissingDocumentsFile = false
                sessionState = .locked
                return outcome
            }

            let diagnostics = makeUnlockDiagnostics(
                unlockMethod: .biometrics,
                passwordSupplied: false,
                keyFileSupplied: false,
                failedAttemptsBeforeAttempt: failedAttemptsBeforeAttempt,
                encryptedData: encryptedData,
                cloudSyncStatus: cloudSyncStatus
            )
            handleUnlockFailure(error, diagnostics: diagnostics)
            return .failed
        }
    }

    /// LocalAuthentication results that are not unlock failures and must not
    /// reach the failure screen: the prompt was never presented because the
    /// app was not foreground-active, the user chose the password fallback
    /// the prompt offers, or the prompt was dismissed. Each leaves the unlock
    /// form as the right next screen.
    private static func biometricOutcomeLeavingDatabaseLocked(
        for error: Error
    ) -> BiometricUnlockOutcome? {
        let nsError = error as NSError
        guard nsError.domain == LAError.errorDomain else { return nil }

        switch LAError.Code(rawValue: nsError.code) {
        case .notInteractive: return .promptUnavailable
        case .userFallback: return .passwordFallback
        case .userCancel, .systemCancel, .appCancel: return .cancelled
        default: return nil
        }
    }

    /// Unlocks, then hands a key file picked for this attempt to `rememberKeyFile` if the attempt itself
    /// unlocked the database, with the reference the attempt started from.
    func unlock(
        password: String, keyFileData: Data?, pickedKeyFileURL: URL?,
        rememberKeyFile: @MainActor (URL, DatabaseReference) async -> Void
    ) async {
        let unlockedReference = databaseReference
        guard await unlock(password: password, keyFileData: keyFileData), let pickedKeyFileURL else { return }
        await rememberKeyFile(pickedKeyFileURL, unlockedReference)
    }

    func loadAssociatedKeyFile() async -> (data: Data, filename: String)? {
        let reference = databaseReference
        guard let associatedKeyFile = try? await CoordinatedFileReader.performBlocking(
            timeout: Self.localDatabaseReadTimeout,
            operation: { () throws -> (data: Data, filename: String)? in
                guard let url = DatabaseListStore.resolveKeyFileURL(for: reference) else { return nil }
                let hasSecurityScope = url.startAccessingSecurityScopedResource()
                defer {
                    if hasSecurityScope {
                        url.stopAccessingSecurityScopedResource()
                    }
                }

                guard let data = try? CoordinatedFileReader.readData(from: url) else { return nil }
                return (data: data, filename: reference.keyFileFilename ?? url.lastPathComponent)
            }
        ) else { return nil }

        refreshDatabaseReference()
        return associatedKeyFile
    }

    func entry(withID entryID: UUID) -> KPEntry? {
        _ = contentRevision
        return entryIndex[entryID]
    }

    func group(withID groupID: UUID) -> KPGroup? {
        _ = contentRevision
        return groupIndex[groupID]
    }

    /// `raw` with every KeePass `{REF:…}` field reference replaced by the value
    /// it points at in the current tree, or `.needsProtectedValue` when one
    /// reaches a password or protected field. Display, copy, and fill only —
    /// never feed the result back into an edit or save.
    func fieldReferenceResolution(of raw: String) -> FieldReferenceResolver.Resolution {
        _ = contentRevision
        guard FieldReferenceResolver.containsReference(raw) else { return .resolved(raw) }
        return currentFieldReferenceResolver().resolve(raw)
    }

    /// `fieldReferenceResolution(of:)` for an ungated display: a reference that
    /// reaches a protected value shows as the concealed-field mask.
    func resolvingFieldReferences(_ raw: String) -> String {
        fieldReferenceResolution(of: raw).value ?? PasswordVisualStyle.concealedText
    }

    /// `fieldReferenceResolution(of:)` for a standard field: one the entry marks
    /// protected needs the gate like a reference that reaches a protected value.
    func fieldReferenceResolution(
        of field: ProtectedStandardField, in entry: KPEntry
    ) -> FieldReferenceResolver.Resolution {
        entry.isProtected(field) ? .needsProtectedValue : fieldReferenceResolution(of: field.value(in: entry))
    }

    /// `resolvingFieldReferences(_:)` for a standard field; a protected one shows as the mask, an empty one as empty.
    func resolvingFieldReferences(of field: ProtectedStandardField, in entry: KPEntry) -> String {
        guard field.value(in: entry).isEmpty == false else { return "" }
        return fieldReferenceResolution(of: field, in: entry).value ?? PasswordVisualStyle.concealedText
    }

    /// Resolves through protected values too. Only for a disclosure that has
    /// passed the session's device-owner gate.
    func resolvingFieldReferencesIncludingProtectedValues(_ raw: String) -> String {
        _ = contentRevision
        guard FieldReferenceResolver.containsReference(raw) else { return raw }
        return currentFieldReferenceResolver().resolve(raw, clearance: .protectedValues).value ?? raw
    }

    /// The entry's decrypted password with field references resolved; empty
    /// when the database is locked. Only behind the device-owner gate.
    func resolvedPassword(for entry: KPEntry) -> String {
        guard let sessionKey, let plaintext = try? entry.password.decrypt(using: sessionKey) else { return "" }
        return resolvingFieldReferencesIncludingProtectedValues(plaintext)
    }

    /// The rating an entry row shows: nil while the setting is off or the
    /// session is locked, and for an empty password or one holding a field
    /// reference, which a row never resolves. `entry` must come from the
    /// current tree: the rating is cached by its ID under `contentRevision`.
    func listPasswordStrength(for entry: KPEntry) -> PasswordStrengthEstimate.Level? {
        guard showsPasswordStrengthInLists, let sessionKey else { return nil }
        return listPasswordStrengths.level(for: entry.id, contentRevision: contentRevision) {
            listPasswordStrengthRatingCount += 1
            guard let password = try? entry.password.decrypt(using: sessionKey),
                  FieldReferenceResolver.containsReference(password) == false else { return nil }
            return PasswordStrengthEstimator.estimate(password)?.level
        }
    }

    private func currentFieldReferenceResolver() -> FieldReferenceResolver {
        if let fieldReferenceResolver { return fieldReferenceResolver }
        let resolver = FieldReferenceResolver(entries: currentRootGroup?.allEntries ?? [], sessionKey: sessionKey)
        fieldReferenceResolver = resolver
        return resolver
    }

    /// Every distinct tag carried by a live entry, unordered — callers sort for
    /// display. Recycled entries contribute nothing.
    var allTags: [String] {
        _ = contentRevision
        return Array(tagEntryIDs.keys)
    }

    /// `allTags` in the order the tag browser renders them: Finder-style
    /// case-insensitive, locale-aware, and numeric-aware, so `tag2` comes
    /// before `tag10` and case variants sit next to each other.
    ///
    /// `localizedStandardCompare` can call two distinct strings `.orderedSame`
    /// (it folds case and character width), and `sorted(by:)` is not a stable
    /// sort, so exact-string comparison breaks those ties. Without it two
    /// equivalent-but-different tags could swap places on every rebuild even
    /// though nothing about them changed.
    var tagsInDisplayOrder: [String] {
        allTags.sorted { lhs, rhs in
            switch lhs.localizedStandardCompare(rhs) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return lhs < rhs
            }
        }
    }

    /// Every entry outside the recycle bin, in tree order — callers sort for
    /// display.
    var allEntries: [KPEntry] {
        _ = contentRevision
        return liveEntries
    }

    /// `allEntries` narrowed to the ones that generate a verification code.
    var verificationCodeEntries: [KPEntry] {
        allEntries.filter { $0.totpConfig != nil }
    }

    /// `allEntries` narrowed to the ones that hold a passkey.
    var passkeyEntries: [KPEntry] {
        allEntries.filter(\.hasPasskey)
    }

    /// The counts the vault root's tiles and the Mac Library show.
    var collectionCounts: DatabaseCollectionCounts {
        let recycleBin = recycleBinGroup
        return DatabaseCollectionCounts(
            allEntries: allEntries.count,
            verificationCodes: allEntries.reduce(0) { $0 + ($1.totpConfig == nil ? 0 : 1) },
            passkeys: allEntries.reduce(0) { $0 + ($1.hasPasskey ? 1 : 0) },
            tags: allTags.count,
            recycleBin: (recycleBin?.entries.count ?? 0) + (recycleBin?.groups.count ?? 0)
        )
    }

    /// How many groups `allEntries` is spread over at most: every group below
    /// the visible root that is not in the recycle bin.
    var allEntriesGroupCount: Int {
        _ = contentRevision
        return liveGroupCount
    }

    /// The recycle bin group; `nil` while the database has none.
    var recycleBinGroup: KPGroup? {
        guard let recycleBinID = currentRootGroup?.recycleBinUUID else { return nil }
        return group(withID: recycleBinID)
    }

    /// How many live entries carry `tag`, matched exact-string.
    func entryCount(forTag tag: String) -> Int {
        _ = contentRevision
        return tagEntryIDs[tag]?.count ?? 0
    }

    /// Live entries carrying `tag`, in tree order.
    func entries(withTag tag: String) -> [KPEntry] {
        _ = contentRevision
        return tagEntryIDs[tag]?.compactMap { entryIndex[$0] } ?? []
    }

    /// The tags an entry stored directly in `groupID` inherits: every ancestor
    /// group's tags, root-most first, then the group's own. Named from the
    /// entry's point of view — a group does not inherit its own tags, but an
    /// entry inside it effectively does, which is what the editor needs in
    /// order to stop suggesting tags the entry already carries by location.
    ///
    /// Empty for an unknown group and for one whose branch has no group tags.
    func inheritedTags(forGroupID groupID: UUID) -> [String] {
        _ = contentRevision
        return TagNormalizer.tags(from: groupInheritedTags[groupID] ?? [])
    }

    /// The group `entryID` currently sits in; `nil` for an unknown entry.
    func parentGroupID(forEntryID entryID: UUID) -> UUID? {
        _ = contentRevision
        return entryParentGroupIDs[entryID]
    }

    /// `inheritedTags(forGroupID:)` for the group currently holding `entryID` —
    /// what the entry gets from where it sits, excluding its own tags. Empty
    /// for an unknown entry.
    func inheritedTags(forEntryID entryID: UUID) -> [String] {
        _ = contentRevision
        guard let parentGroupID = entryParentGroupIDs[entryID] else { return [] }
        return inheritedTags(forGroupID: parentGroupID)
    }

    /// The two chip groups the entry detail screen draws: the tags `entryID`
    /// stores itself, then the ones it carries only because of where it sits.
    /// Concatenated they are exactly that entry's effective tags in index
    /// order, because this splits that one list rather than deriving a second
    /// — so a chip on the screen and a hit in the tag browser cannot disagree.
    /// A tag on both the entry and an ancestor group lands in `own` only.
    /// Both lists are empty for an unknown entry.
    func detailTags(forEntryID entryID: UUID) -> (own: [String], inherited: [String]) {
        _ = contentRevision
        guard let entry = entryIndex[entryID] else { return ([], []) }
        let own = TagNormalizer.tags(from: entry.tags)
        let effective = Self.effectiveTags(
            for: entry,
            inheritedGroupTags: inheritedTags(forEntryID: entryID)
        )
        return (own, Array(effective.dropFirst(own.count)))
    }

    struct InheritedTagSource: Equatable {
        let tag: String
        let groupID: UUID
        let groupName: String
    }

    /// `detailTags(forEntryID:).inherited`, each with the root-most ancestor group carrying it:
    /// the one whose occurrence `effectiveTags` keeps. Empty for an unknown entry.
    func inheritedTagSources(forEntryID entryID: UUID) -> [InheritedTagSource] {
        _ = contentRevision
        let inherited = detailTags(forEntryID: entryID).inherited
        guard inherited.isEmpty == false, let root = currentRootGroup,
              let parentID = entryParentGroupIDs[entryID],
              let chain = Self.groupChain(to: parentID, in: root) else { return [] }
        var sources: [String: KPGroup] = [:]
        for group in chain {
            for tag in TagNormalizer.tags(from: group.tags) where sources[tag] == nil {
                sources[tag] = group
            }
        }
        return inherited.compactMap { tag in
            sources[tag].map { InheritedTagSource(tag: tag, groupID: $0.id, groupName: $0.name) }
        }
    }

    /// The groups from `root` down to `groupID`, both included.
    private static func groupChain(to groupID: UUID, in root: KPGroup) -> [KPGroup]? {
        if root.id == groupID { return [root] }
        for child in root.groups {
            if let chain = groupChain(to: groupID, in: child) { return [root] + chain }
        }
        return nil
    }

    /// Decoded image data of the entry's custom icon, if the database defines
    /// one for it in `Meta/CustomIcons`.
    func customIconData(for entry: KPEntry) -> Data? {
        guard let uuid = entry.customIconUUID else { return nil }
        return currentMeta?.customIcons[uuid]
    }

    /// Decoded image data of the group's custom icon, if the database defines
    /// one for it in `Meta/CustomIcons`.
    func customIconData(for group: KPGroup) -> Data? {
        guard let uuid = group.customIconUUID else { return nil }
        return currentMeta?.customIcons[uuid]
    }

    /// One image from `Meta/CustomIcons`, addressable by the picker.
    struct CustomIcon: Identifiable, Sendable, Hashable {
        let id: UUID
        let data: Data
        var name: String = ""
    }

    /// The database's custom icons, in a stable order.
    ///
    /// `Meta/CustomIcons` is a dictionary and KDBX fixes no order for it, so the
    /// UUID is what the sort runs on — an arbitrary order that at least does not
    /// reshuffle the grid between openings of the same database.
    var customIcons: [CustomIcon] {
        _ = contentRevision
        guard let icons = currentMeta?.customIcons else { return [] }
        return icons
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { CustomIcon(id: $0.key, data: $0.value, name: currentMeta?.customIconNames[$0.key] ?? "") }
    }

    private func validateCustomIconEditing() throws {
        guard !isReadOnly else { throw SaveError.databaseIsReadOnly }
        guard case .unlocked = sessionState, !isSaving, saveConflict == nil else { throw SaveError.saveContextUnavailable }
    }

    func renameCustomIcon(_ uuid: UUID, name: String) throws {
        try validateCustomIconEditing()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard currentMeta?.customIcons[uuid] != nil else { throw DatabaseDraft.DraftError.customIconUnavailable }
        guard (currentMeta?.customIconNames[uuid] ?? "") != name else { return }
        try applyEntryEdit(.renameCustomIcon(iconUUID: uuid, name: name))
    }

    func deleteCustomIcon(_ uuid: UUID) throws {
        try validateCustomIconEditing()
        try applyEntryEdit(.deleteCustomIcon(iconUUID: uuid))
    }

    /// Resolves and decodes attachment bytes for `attachment` against the
    /// currently unlocked database's inner-header binary pool. Decoding runs
    /// off the main thread; returns `nil` for dangling refs or when no
    /// database is unlocked.
    func attachmentData(for attachment: KPAttachment) async -> Data? {
        guard let binaryPool = currentBinaryPool else { return nil }
        return await Task.detached(priority: .userInitiated) {
            binaryPool[attachment.ref]?.data
        }.value
    }

    /// The attachment's bytes without the off-main decode `attachmentData`
    /// does, for callers that move them off the main actor themselves.
    func attachmentBytes(for attachment: KPAttachment) -> Data? {
        currentBinaryPool?[attachment.ref]?.data
    }

    /// The attachment's size in bytes, or `nil` for a dangling ref.
    func attachmentByteCount(for attachment: KPAttachment) -> Int? {
        currentBinaryPool?[attachment.ref]?.data.count
    }

    /// Import memory is bounded independently of the writer's exact framing/XML limit.
    var attachmentImportByteBudget: Int {
        guard let pool = currentBinaryPool else { return 0 }
        return pool.rawFields.reduce(KDBXContainer.maxDecompressedPayloadSize) { max(0, $0 - $1.count) }
    }

    /// The pool the UI resolves attachments against, the draft's taking
    /// precedence for the same reason as `currentMeta`: an attachment added in
    /// an edit that has not saved yet must still open.
    private var currentBinaryPool: BinaryPool? {
        draft?.binaryPoolFields.map(BinaryPool.init(rawFields:)) ?? binaryPool
    }

    /// The entry's folder location below the visible root as a display string
    /// ("Parent / Child"). `nil` for entries sitting directly under the
    /// visible root and for unknown IDs.
    func folderPath(forEntryID entryID: UUID) -> String? {
        folderPathComponents(forEntryID: entryID).map { $0.joined(separator: " / ") }
    }

    /// `folderPath(forEntryID:)` as group names, so a name containing " / " stays one component.
    func folderPathComponents(forEntryID entryID: UUID) -> [String]? {
        folderPathGroups(forEntryID: entryID)?.map(\.name)
    }

    /// One group of an entry's folder path.
    struct FolderPathGroup: Hashable, Identifiable, Sendable {
        let id: UUID
        let name: String
    }

    /// The groups `folderPath(forEntryID:)` names, outermost first.
    func folderPathGroups(forEntryID entryID: UUID) -> [FolderPathGroup]? {
        _ = contentRevision
        return entryFolderPaths[entryID]
    }

    func isEntryInRecycleBin(entryID: UUID) -> Bool {
        recycleBinEntryIDs.contains(entryID)
    }

    func isGroupInRecycleBin(groupID: UUID) -> Bool {
        recycleBinGroupIDs.contains(groupID)
    }

    func isGroupProtectedFromDeletion(groupID: UUID) -> Bool {
        guard let root = currentRootGroup else { return true }
        if groupID == root.id {
            return true
        }
        if let visibleRootGroupID, groupID == visibleRootGroupID {
            return true
        }

        guard let recycleBinID = root.recycleBinUUID else {
            return false
        }

        if groupID == recycleBinID {
            return true
        }

        guard let group = groupIndex[groupID] else {
            return false
        }

        return Self.group(group, containsGroupID: recycleBinID)
    }

    func groupDeletionSummary(forGroupID groupID: UUID) -> GroupDeletionSummary? {
        guard let group = groupIndex[groupID] else { return nil }
        return GroupDeletionSummary(
            name: group.name,
            entryCount: groupEntryCounts[groupID] ?? group.allEntries.count,
            nestedGroupCount: Self.nestedGroupCount(in: group)
        )
    }

    func applyEntryEdit(_ edit: EntryEdit) throws {
        stageDraft(try makeWorkingDraft().apply(edit))
    }

    func createEntry(parentGroupID: UUID, draft payload: EntryDraftPayload) throws -> UUID {
        let staged = try makeWorkingDraft().apply(.createEntry(parentGroupID: parentGroupID, draft: payload))
        guard let entryID = Self.findGroup(parentGroupID, in: staged.rootGroup)?.entries.last?.id else {
            throw SaveError.saveContextUnavailable
        }
        stageDraft(staged)
        return entryID
    }

    private func stageDraft(_ staged: DatabaseDraft) {
        revokePendingCloudRekey()
        draft = staged
        saveConflict = nil
        refreshCredentialStoreForCurrentTreeIfNeeded()
        resetInactivityTimer()
    }

    enum PasswordImportFailure: Error, Equatable {
        case sessionUnavailable
        case destinationUnavailable
        case saveInProgress
        /// The tree changed while the entries were being built on it.
        case databaseChanged
    }

    enum PasswordImportOutcome: Equatable {
        case saved
        /// The entries are in the draft, but the file changed elsewhere; the
        /// save-conflict alert decides what happens to them.
        case awaitingConflictResolution
        /// The entries are in the draft but the write failed; the workspace's
        /// unsaved-changes banner offers the retry.
        case saveFailed(message: String)
    }

    /// Title, user name, and website of every entry outside the recycle bin,
    /// for the import screen's duplicate check. Recycled entries do not count,
    /// so importing again brings back what was thrown away.
    var importDuplicateCandidates: [PasswordImport.LoginIdentity] {
        _ = contentRevision
        return entryIndex.values
            .filter { recycleBinEntryIDs.contains($0.id) == false }
            .map { PasswordImport.LoginIdentity(title: $0.title, username: $0.username, url: $0.url) }
    }

    /// The same entries' Wi-Fi network names and attachments too, for the
    /// credential exchange import, which also brings networks and SSH keys.
    var credentialImportDuplicateCandidates: ItemImportDuplicateCandidates {
        _ = contentRevision
        let entries = entryIndex.values.filter { recycleBinEntryIDs.contains($0.id) == false }
        return ItemImportDuplicateCandidates(
            logins: entries.map { PasswordImport.LoginIdentity(title: $0.title, username: $0.username, url: $0.url) },
            wifiNetworkNames: entries.compactMap { entry in
                entry.customFields[ItemImport.wifiFieldKeys.ssid].flatMap { $0.isEmpty ? nil : $0 }
            },
            attachmentRefs: entries.flatMap(\.attachments).map(\.ref),
            attachmentPool: currentBinaryPool
        )
    }

    nonisolated static func stageImportedEntries(
        _ base: DatabaseDraft,
        _ drafts: [EntryDraftPayload],
        _ groupID: UUID
    ) async throws -> DatabaseDraft {
        try await Task.detached(priority: .userInitiated) {
            try base.creatingEntries(drafts, inGroup: groupID)
        }.value
    }

    /// Adds imported entries to `groupID` and saves them through the normal
    /// save path. The entries are built off the main actor in one pass and go
    /// into the draft as one change, so the tree and search index are rebuilt
    /// once rather than once per entry.
    func importEntries(_ drafts: [EntryDraftPayload], into groupID: UUID) async throws -> PasswordImportOutcome {
        guard case .unlocked = sessionState, sessionKey != nil else {
            throw PasswordImportFailure.sessionUnavailable
        }
        if isReadOnly {
            throw SaveError.databaseIsReadOnly
        }
        // `save()` no-ops behind an in-flight save, which would report an
        // import as saved before it was written.
        guard isSaving == false else {
            throw PasswordImportFailure.saveInProgress
        }
        // `recycleBinGroupIDs` holds the groups inside the bin, not the bin itself.
        guard groupIndex[groupID] != nil,
              groupID != currentRootGroup?.recycleBinUUID,
              recycleBinGroupIDs.contains(groupID) == false else {
            throw PasswordImportFailure.destinationUnavailable
        }

        let base = try makeWorkingDraft()
        let expectedLockCycleID = lockCycleID
        let expectedContentRevision = contentRevision
        let staged = try await importStagingOperation(base, drafts, groupID)

        // Every change to the tree bumps `contentRevision`, so an unchanged
        // revision means `base` is still the working draft. A session that
        // is `.unlocking` without a lock in between is replacing its tree
        // (Sync Now or a conflict reload), which is a change, not a lock.
        guard expectedLockCycleID == lockCycleID else {
            throw PasswordImportFailure.sessionUnavailable
        }
        guard case .unlocked = sessionState, expectedContentRevision == contentRevision else {
            throw PasswordImportFailure.databaseChanged
        }
        guard isSaving == false else {
            throw PasswordImportFailure.saveInProgress
        }
        draft = staged
        saveConflict = nil
        refreshCredentialStoreForCurrentTreeIfNeeded()
        resetInactivityTimer()

        // Once the entries are staged, a failed write must not read as a
        // failed import: retrying would stage them a second time.
        do {
            try await save()
        } catch {
            return .saveFailed(message: DatabaseSaveError(error).localizedDescription)
        }
        return saveConflict == nil ? .saved : .awaitingConflictResolution
    }

    func deleteEntry(_ entryID: UUID, sendToRecycleBin: Bool) throws {
        try applyEntryEdit(.deleteEntry(entryID: entryID, sendToRecycleBin: sendToRecycleBin))

        // A recycled entry still exists in the rebuilt index, so a mounted
        // detail view cannot observe its disappearance and close itself.
        if workspace.selectedEntryID == entryID, entryIndex[entryID] != nil {
            workspace.selectedEntryID = nil
        }
    }

    func deleteGroup(_ groupID: UUID, sendToRecycleBin: Bool) throws {
        let affectedGroupIDs = groupIndex[groupID].map(Self.groupIDs(in:)) ?? []
        let affectedEntryIDs = Set(groupIndex[groupID]?.allEntries.map(\.id) ?? [])

        try applyEntryEdit(.deleteGroup(groupID: groupID, sendToRecycleBin: sendToRecycleBin))

        if let selectedGroupID = workspace.selectedGroupID, affectedGroupIDs.contains(selectedGroupID) {
            workspace.selectedGroupID = workspaceRootGroupID
        }
        // Deselect only an entry that still exists (recycled with its group);
        // a permanently deleted one is handled as in `synchronizeSelections()`.
        if let selectedEntryID = workspace.selectedEntryID, affectedEntryIDs.contains(selectedEntryID),
           entryIndex[selectedEntryID] != nil {
            workspace.selectedEntryID = nil
        }
    }

    func createGroup(named name: String, in parentGroupID: UUID) throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedName.isEmpty == false else { return }
        try applyEntryEdit(.createGroup(parentGroupID: parentGroupID, name: trimmedName))
    }

    /// Moves an entry into another group. Silently drops a request that would
    /// change nothing — a vanished entry or destination, or the group the
    /// entry already sits in — the same way `setGroupIcon` screens no-ops.
    func moveEntry(entryID: UUID, toGroupID: UUID) throws {
        guard entryIndex[entryID] != nil else { return }
        guard groupIndex[toGroupID] != nil else { return }
        guard entryParentGroupIDs[entryID] != toGroupID else { return }
        try applyEntryEdit(.moveEntry(entryID: entryID, destinationGroupID: toGroupID))
    }

    /// Moves several entries into one group as a single staged change, so the
    /// tree is rebuilt once and one save writes them all. Entries that are
    /// gone, in the recycle bin, or already in the destination are skipped,
    /// and a destination that is gone or in the recycle bin drops the request;
    /// a draft-level refusal stages nothing.
    func moveEntries(entryIDs: Set<UUID>, toGroupID: UUID) throws {
        // The selection outlives the screens that gate it, so a database
        // switched to read-only in between is refused here.
        guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
        // `recycleBinGroupIDs` holds the groups inside the bin, not the bin itself.
        guard groupIndex[toGroupID] != nil,
              toGroupID != currentRootGroup?.recycleBinUUID,
              recycleBinGroupIDs.contains(toGroupID) == false else { return }
        // Tree order, so the entries arrive in the order they were listed in.
        let movableEntryIDs = (currentRootGroup?.allEntries ?? []).map(\.id).filter { entryID in
            entryIDs.contains(entryID)
                && recycleBinEntryIDs.contains(entryID) == false
                && entryParentGroupIDs[entryID] != toGroupID
        }
        guard movableEntryIDs.isEmpty == false else { return }

        var staged = try makeWorkingDraft()
        for entryID in movableEntryIDs {
            staged = try staged.apply(.moveEntry(entryID: entryID, destinationGroupID: toGroupID))
        }
        stageDraft(staged)
    }

    /// Sends several entries to the recycle bin as one staged change, the way
    /// `moveEntries` moves them. Entries that are gone or already in the bin
    /// are skipped.
    func recycleEntries(entryIDs: Set<UUID>) throws {
        guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
        let recyclableEntryIDs = (currentRootGroup?.allEntries ?? []).map(\.id).filter { entryID in
            entryIDs.contains(entryID) && recycleBinEntryIDs.contains(entryID) == false
        }
        guard recyclableEntryIDs.isEmpty == false else { return }

        var staged = try makeWorkingDraft()
        for entryID in recyclableEntryIDs {
            staged = try staged.apply(.deleteEntry(entryID: entryID, sendToRecycleBin: true))
        }
        stageDraft(staged)

        // A recycled entry still exists in the rebuilt index, so a mounted
        // detail view cannot observe its disappearance and close itself.
        if let selectedEntryID = workspace.selectedEntryID, recyclableEntryIDs.contains(selectedEntryID) {
            workspace.selectedEntryID = nil
        }
    }

    /// The entries another one can be merged into: those for the same website
    /// or with the same title first, then every other in the list's order. Left out
    /// are recycled entries and, for a source with a passkey, entries whose own
    /// passkey the merge would have to drop.
    /// Matching websites across a large database takes a while, so it runs off
    /// the main actor; a lock meanwhile answers with nothing.
    func mergeTargets(forEntryID entryID: UUID) async -> (suggested: [UUID], others: [UUID]) {
        guard let source = entryIndex[entryID] else { return ([], []) }
        let recycledIDs = recycleBinEntryIDs
        let candidates = (currentRootGroup?.allEntries ?? []).filter { $0.id != entryID && recycledIDs.contains($0.id) == false }
        let expectedLockCycleID = lockCycleID
        let targets = await Task.detached(priority: .userInitiated) {
            Self.mergeTargets(for: source, among: candidates)
        }.value
        guard expectedLockCycleID == lockCycleID else { return ([], []) }
        return (targets.suggested, sortedEntries(targets.others.compactMap { entryIndex[$0] }).map(\.id))
    }

    nonisolated private static func mergeTargets(for source: KPEntry, among candidates: [KPEntry]) -> (suggested: [UUID], others: [UUID]) {
        let targets = candidates.filter { EntryMerge.passkeysAllowMerge(source: source, target: $0) }
        var sites = source.additionalURLs.map(SiteRequest.url)
        if source.url.isEmpty == false, source.isProtected(.url) == false {
            sites.insert(.url(source.url), at: 0)
        }
        if let relyingParty = source.customFields[PasskeyCredential.relyingPartyKey], relyingParty.isEmpty == false {
            sites.append(.domain(relyingParty))
        }
        let matches = CredentialMatcher.interactiveMatches(from: targets, for: sites)
        let siteMatches = matches.exact + matches.possible
        let title = source.title
        let sameTitle = targets.filter { $0.title.isEmpty == false && $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame }
        var suggestedIDs = Set<UUID>()
        let suggested = (siteMatches + sameTitle).map(\.id).filter { suggestedIDs.insert($0).inserted }
        return (suggested, targets.map(\.id).filter { suggestedIDs.contains($0) == false })
    }

    /// What merging would change, without staging it.
    func previewEntryMerge(sourceID: UUID, targetID: UUID, takingFromSource: Set<EntryMergeField>) throws -> EntryMergePreview {
        _ = contentRevision
        let merge = try makeWorkingDraft().entryMerge(sourceID: sourceID, targetID: targetID, takingFromSource: takingFromSource)
        return EntryMergePreview(conflicts: merge.conflicts, additions: merge.additions)
    }

    /// Merges the source into the target and recycles the source as one staged
    /// change. A selected source hands its selection to the entry that now
    /// holds its data.
    func mergeEntry(sourceID: UUID, into targetID: UUID, takingFromSource: Set<EntryMergeField>) throws {
        // The review outlives the menu that gated it.
        guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
        try applyEntryEdit(.mergeEntry(sourceID: sourceID, targetID: targetID, takingFromSource: takingFromSource))
        if workspace.selectedEntryID == sourceID {
            workspace.selectedEntryID = targetID
        }
    }

    /// Reparents a group under another group. No-ops mirror `moveEntry`'s
    /// (vanished IDs, the current parent, the group itself); draft-level
    /// refusals — a cycle, a protected group, a sibling name collision in the
    /// destination — propagate so the caller can present them.
    ///
    /// Selection needs no fixing here: a move removes no IDs, so
    /// `synchronizeSelections()` (run by the draft rebuild) keeps everything
    /// valid on its own.
    func moveGroup(groupID: UUID, toGroupID: UUID) throws {
        guard groupID != toGroupID else { return }
        guard groupIndex[groupID] != nil else { return }
        guard toGroupID != currentRootGroup?.recycleBinUUID,
              recycleBinGroupIDs.contains(toGroupID) == false,
              let destination = groupIndex[toGroupID] else { return }
        guard destination.groups.contains(where: { $0.id == groupID }) == false else { return }
        try applyEntryEdit(.moveGroup(groupID: groupID, destinationGroupID: toGroupID))
    }

    enum RecycleBinItem: Hashable, Identifiable {
        case entry(UUID)
        case group(UUID)

        var id: String {
            switch self {
            case .entry(let id): "restore-entry-\(id)"
            case .group(let id): "restore-group-\(id)"
            }
        }
    }

    func canRestore(_ item: RecycleBinItem) -> Bool {
        guard case .unlocked = sessionState, !isReadOnly, !isSaving, saveConflict == nil else { return false }
        switch item {
        case .entry(let id):
            return entryIndex[id] != nil && isEntryInRecycleBin(entryID: id)
        case .group(let id):
            return groupIndex[id] != nil && id != currentRootGroup?.recycleBinUUID
                && isGroupInRecycleBin(groupID: id) && !isGroupProtectedFromDeletion(groupID: id)
        }
    }

    /// Where an item lying directly in the recycle bin came from and when it
    /// was put there. Nil for anything else: inside a recycled group,
    /// `LocationChanged` dates the item's last move, not its deletion. The
    /// date also needs `PreviousParentGroup`: versions before 1.15 recycled
    /// without stamping either, leaving an older move's `LocationChanged`.
    func recycleBinOrigin(for item: RecycleBinItem) -> RecycleBinOrigin? {
        _ = contentRevision
        guard let bin = recycleBinGroup else { return nil }
        let xml: OpaqueXMLNodes
        let deletedAt: Date?
        switch item {
        case .entry(let id):
            guard let entry = bin.entries.first(where: { $0.id == id }) else { return nil }
            xml = entry.unknownXML
            deletedAt = entry.locationChanged
        case .group(let id):
            guard let group = bin.groups.first(where: { $0.id == id }) else { return nil }
            xml = group.unknownXML
            deletedAt = group.locationChanged
        }
        guard let parentID = PreviousParentGroupXML.parentID(in: xml) else { return nil }
        var groupName: String?
        if let parent = groupIndex[parentID], parentID != bin.id, isGroupInRecycleBin(groupID: parentID) == false {
            groupName = parentID == visibleRootGroupID ? databaseDisplayName : parent.name
        }
        guard groupName != nil || deletedAt != nil else { return nil }
        return RecycleBinOrigin(groupName: groupName, deletedAt: deletedAt)
    }

    func restoreDestinationOptions(for item: RecycleBinItem) -> [MoveDestinationOption] {
        guard canRestore(item) else { return [] }
        switch item {
        case .entry(let id): return moveDestinationOptions(forEntryID: id)
        case .group(let id): return moveDestinationOptions(forGroupID: id)
        }
    }

    func originalRestoreDestination(for item: RecycleBinItem) -> UUID? {
        let xml: OpaqueXMLNodes?
        switch item {
        case .entry(let id): xml = entryIndex[id]?.unknownXML
        case .group(let id): xml = groupIndex[id]?.unknownXML
        }
        guard let xml, let id = PreviousParentGroupXML.parentID(in: xml),
              restoreDestinationOptions(for: item).contains(where: { $0.id == id }) else { return nil }
        return id
    }

    func restore(_ item: RecycleBinItem, toGroupID destinationID: UUID) throws {
        guard !isReadOnly else { throw SaveError.databaseIsReadOnly }
        guard restoreDestinationOptions(for: item).contains(where: { $0.id == destinationID }) else {
            throw DatabaseDraft.DraftError.restoreUnavailable
        }
        switch item {
        case .entry(let id): try applyEntryEdit(.restoreEntry(entryID: id, destinationGroupID: destinationID))
        case .group(let id): try applyEntryEdit(.restoreGroup(groupID: id, destinationGroupID: destinationID))
        }
    }

    /// The groups this entry could move into, in tree order from the visible
    /// root, with the recycle-bin subtree pruned. Empty for an unknown entry.
    func moveDestinationOptions(forEntryID entryID: UUID) -> [MoveDestinationOption] {
        _ = contentRevision
        guard entryIndex[entryID] != nil else { return [] }
        return moveDestinationOptions(
            prunedSubtreeID: nil,
            currentParentID: entryParentGroupIDs[entryID]
        )
    }

    /// The groups these entries could move into together. The current parent
    /// is flagged only when every entry shares it: entries picked from several
    /// groups have no single place they already are. Empty when none of the
    /// entries is known.
    func moveDestinationOptions(forEntryIDs entryIDs: Set<UUID>) -> [MoveDestinationOption] {
        _ = contentRevision
        let parentGroupIDs = Set(entryIDs.compactMap { entryParentGroupIDs[$0] })
        guard let parentGroupID = parentGroupIDs.first else { return [] }
        return moveDestinationOptions(
            prunedSubtreeID: nil,
            currentParentID: parentGroupIDs.count == 1 ? parentGroupID : nil
        )
    }

    /// The groups this group could move under: same walk as the entry
    /// variant, additionally pruning the moved group's own subtree — a group
    /// cannot become its own descendant. Empty for an unknown group.
    func moveDestinationOptions(forGroupID groupID: UUID) -> [MoveDestinationOption] {
        _ = contentRevision
        guard groupIndex[groupID] != nil else { return [] }
        return moveDestinationOptions(
            prunedSubtreeID: groupID,
            currentParentID: currentRootGroup.flatMap { Self.parentGroupID(of: groupID, in: $0) }
        )
    }

    /// The groups a new entry could be created in, for the entry editor's
    /// destination row. Same walk as the move variants — the recycle bin is
    /// never a destination — with `currentGroupID` marked as the one the form
    /// is already aimed at.
    func groupDestinationOptions(currentGroupID: UUID?) -> [MoveDestinationOption] {
        _ = contentRevision
        return moveDestinationOptions(prunedSubtreeID: nil, currentParentID: currentGroupID)
    }

    private func moveDestinationOptions(
        prunedSubtreeID: UUID?,
        currentParentID: UUID?
    ) -> [MoveDestinationOption] {
        // The workspace root, so a Mac wrapper holding only the bin is still a destination.
        guard let visibleRoot = workspaceRootGroupID.flatMap(group(withID:)) else { return [] }
        let recycleBinID = currentRootGroup?.recycleBinUUID
        var options: [MoveDestinationOption] = []

        func collect(_ group: KPGroup, depth: Int) {
            guard group.id != recycleBinID, group.id != prunedSubtreeID else { return }
            options.append(
                MoveDestinationOption(
                    id: group.id,
                    name: group.name,
                    depth: depth,
                    isCurrentParent: group.id == currentParentID
                )
            )
            for child in group.groups {
                collect(child, depth: depth + 1)
            }
        }

        collect(visibleRoot, depth: 0)
        return options
    }

    private static func parentGroupID(of groupID: UUID, in group: KPGroup) -> UUID? {
        if group.groups.contains(where: { $0.id == groupID }) {
            return group.id
        }
        for child in group.groups {
            if let found = parentGroupID(of: groupID, in: child) {
                return found
            }
        }
        return nil
    }

    /// Whether search and AutoFill currently skip this group, taking an
    /// inherited `<EnableSearching>` from an ancestor into account. Resolved
    /// once per tree rebuild, like `isGroupInRecycleBin`.
    func isGroupExcludedFromAutoFill(groupID: UUID) -> Bool {
        _ = contentRevision
        return autoFillExcludedGroupIDs.contains(groupID)
    }

    /// True when the exclusion comes from an ancestor rather than from this
    /// group, so the UI can explain why a group is skipped without a toggle
    /// that looks broken.
    func isGroupExclusionInherited(groupID: UUID) -> Bool {
        _ = contentRevision
        guard groupIndex[groupID]?.searchingEnabled?.boolValue == nil else { return false }
        return autoFillExcludedGroupIDs.contains(groupID)
    }

    /// Changes which of the standard KDBX icons a group displays.
    ///
    /// Ignores an `iconID` outside the standard set: KDBX stores `<IconID>` as a
    /// bare integer, so an unmapped value would be written happily and then render
    /// as whatever fallback each client picks.
    ///
    /// Applies even when `iconID` already matches, as long as the group still
    /// carries a custom icon — that case is precisely the one where the standard
    /// icon isn't the one being shown, so it is not a no-op.
    func setGroupIcon(_ iconID: Int, groupID: UUID) throws {
        guard KPEntry.standardIconNames[iconID] != nil else { return }
        guard let group = groupIndex[groupID] else { return }
        guard group.iconID != iconID || group.customIconUUID != nil else { return }
        try applyEntryEdit(.setGroupIcon(groupID: groupID, iconID: iconID))
    }

    /// Changes which icon an entry displays.
    ///
    /// Ignores an `iconID` outside the standard set for the same reason
    /// `setGroupIcon` does, and ignores a custom icon the database does not
    /// define — a `<CustomIconUUID>` pointing at nothing renders as each
    /// client's own fallback, which is worse than the icon the entry has.
    ///
    /// A selection that already matches is still not always a no-op: choosing
    /// the standard icon an entry nominally carries is exactly how a custom icon
    /// gets cleared, so only an unchanged pair of both values is dropped.
    func setEntryIcon(_ icon: EntryIconSelection, entryID: UUID) throws {
        guard let entry = entryIndex[entryID] else { return }

        switch icon {
        case .standard(let iconID):
            guard KPEntry.standardIconNames[iconID] != nil else { return }
            guard entry.iconID != iconID || entry.customIconUUID != nil else { return }
        case .custom(let uuid):
            guard currentMeta?.customIcons[uuid] != nil else { return }
            guard entry.customIconUUID != uuid else { return }
        }

        try applyEntryEdit(.setEntryIcon(entryID: entryID, icon: icon))
    }

    /// Why a favicon download produced no icon. Each case is a different thing
    /// to tell the user, which is why they are not one "it didn't work".
    enum FaviconDownloadFailure: LocalizedError, Equatable {
        /// The entry has no address, or one that names no public host — an IP,
        /// `localhost`, or an internal-only name, none of which a favicon
        /// service can be asked about.
        case noPublicDomain
        /// The host had nothing to give, or gave something unusable.
        case noIconAvailable
        /// The entry is gone, or the database stopped accepting edits, between
        /// the button being offered and being tapped.
        case entryNotEditable

        var errorDescription: String? {
            switch self {
            case .noPublicDomain:
                String(localized: "This entry has no website address to download an icon from. Add one to the entry first.")
            case .noIconAvailable:
                String(localized: "No icon could be downloaded for this website. It may not have one, or the connection failed.")
            case .entryNotEditable:
                String(localized: "This entry can no longer be edited. It may have been deleted, or the database may have been reopened read-only.")
            }
        }
    }

    /// Downloads the entry's website icon, stores it in the database, and points
    /// the entry at it.
    ///
    /// The fetch, the cache read and the re-encode all happen off the main
    /// actor, in `FaviconIconEncoder.downloadedIconData(for:)` — the image is
    /// untrusted input of a size the host picks, and decoding it here would
    /// block the UI for as long as it took.
    ///
    /// Unlike the automatic favicons in lists, this runs whatever the "show
    /// website icons" setting says — the setting governs fetching KeeForge does
    /// on its own, and this is the user asking.
    func downloadFavicon(forEntryID entryID: UUID) async throws {
        // Throwing rather than returning: the picker reads a clean return as
        // success and dismisses, which would show a stored icon that isn't one.
        guard isReadOnly == false, let entry = entryIndex[entryID] else {
            throw FaviconDownloadFailure.entryNotEditable
        }
        guard let domain = FaviconService.extractDomain(from: entry.url) else {
            throw FaviconDownloadFailure.noPublicDomain
        }

        let downloaded = await FaviconIconEncoder.downloadedIconData(for: domain)
        // Point of no return: everything below lands in the draft, so a caller
        // that gave up during the fetch is told so rather than handed an edit
        // it no longer wants.
        try Task.checkCancellation()
        guard let imageData = downloaded else {
            throw FaviconDownloadFailure.noIconAvailable
        }

        // Downloading the icon an entry already displays is a no-op for the same
        // reason re-picking the current icon is in `setEntryIcon`: the edit would
        // cost a history version, a re-encrypt and a save for no visible change.
        if let current = entry.customIconUUID, currentMeta?.customIcons[current] == imageData {
            return
        }

        try applyEntryEdit(
            .addEntryCustomIcon(entryID: entryID, iconUUID: UUID(), imageData: imageData)
        )
    }

    /// Whether `downloadFavicon(forEntryID:)` has an address to work from, so
    /// the picker can present the action as unavailable instead of offering a
    /// button whose only possible outcome is an error.
    func canDownloadFavicon(forEntryID entryID: UUID) -> Bool {
        guard isReadOnly == false, let entry = entryIndex[entryID] else { return false }
        return FaviconService.extractDomain(from: entry.url) != nil
    }

    /// Applies the group editor's payload: name, tags, notes, standard icon and
    /// AutoFill visibility in one edit.
    ///
    /// Rejects an empty name here, the way `createGroup` does, so the draft
    /// layer's guard stays a backstop rather than a user-visible error. An
    /// `iconID` outside the standard set is ignored for the same reason
    /// `setGroupIcon` ignores it — KDBX would store the bare integer happily and
    /// every client would render its own fallback.
    func updateGroup(groupID: UUID, draft: GroupDraftPayload, parentGroupID: UUID? = nil) throws {
        guard sessionState == .unlocked, !isReadOnly, !isSaving,
              groupID != currentRootGroup?.recycleBinUUID, !isGroupInRecycleBin(groupID: groupID) else {
            throw SaveError.saveContextUnavailable
        }
        guard groupIndex[groupID] != nil else { return }
        var draft = draft
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft.name.isEmpty == false else { return }
        guard KPEntry.standardIconNames[draft.iconID] != nil else { return }
        var staged = try makeWorkingDraft().apply(.updateGroup(groupID: groupID, draft: draft))
        let destinations = moveDestinationOptions(forGroupID: groupID)
        // Moving to the current parent would reorder the group among its siblings.
        if let parentGroupID, destinations.contains(where: { $0.id == parentGroupID && $0.isCurrentParent }) == false {
            guard destinations.contains(where: { $0.id == parentGroupID }) else {
                throw DatabaseDraft.DraftError.moveDestinationInsideMovedGroup(groupID: groupID, destinationGroupID: parentGroupID)
            }
            staged = try staged.apply(.moveGroup(groupID: groupID, destinationGroupID: parentGroupID))
        }
        stageDraft(staged)
    }

    /// One stored version with its position in `KPEntry.history`. Restoring addresses the
    /// raw array, so the index has to survive the display sort.
    struct EntryHistoryVersion: Identifiable, Sendable {
        let index: Int
        let entry: KPEntry

        var id: Int { index }
    }

    /// The entry's stored earlier versions, newest first.
    ///
    /// Sorted here rather than trusted from the file: KDBX fixes no order, and KeePass and
    /// KeePassXC append chronologically while this app's edit path prepends. Versions
    /// without a timestamp sort last.
    func history(forEntryID entryID: UUID) -> [EntryHistoryVersion] {
        _ = contentRevision
        let versions = entryIndex[entryID]?.history ?? []
        // KDBX timestamps are second-resolution and `sorted` is not documented as
        // stable, so ties fall back to storage order: the list and the version
        // screen each recompute this, and they must agree on which row is which.
        return versions.enumerated()
            .map { EntryHistoryVersion(index: $0.offset, entry: $0.element) }
            .sorted { lhs, rhs in
                switch (lhs.entry.lastModificationTime, rhs.entry.lastModificationTime) {
                case let (left?, right?): return left == right ? lhs.index < rhs.index : left > right
                case (nil, _?): return false
                case (_?, nil): return true
                case (nil, nil): return lhs.index < rhs.index
                }
            }
    }

    /// Whether restoring would keep the state it replaces, so the confirmation does not
    /// promise an undo the database's history caps cannot honour.
    ///
    /// Asks a working draft rather than `draft`, which is nil until the first edit.
    func restoreKeepsReplacedState(entryID: UUID) -> Bool {
        _ = contentRevision
        return (try? makeWorkingDraft())?.restoreKeepsReplacedState(entryID: entryID) ?? false
    }

    /// Makes the entry's `historyIndex`-th stored version current again.
    /// `historyIndex` addresses `KPEntry.history` in storage order — pass
    /// `EntryHistoryVersion.index`, never a position in the sorted display list.
    func restoreEntryVersion(entryID: UUID, historyIndex: Int) throws {
        try applyEntryEdit(.restoreEntryVersion(entryID: entryID, historyIndex: historyIndex))
    }

    func setGroupExcludedFromAutoFill(_ excluded: Bool, groupID: UUID) throws {
        // Re-including writes an explicit `True` rather than `inherit`, so that
        // a group inside an excluded parent can actually be turned back on.
        try applyEntryEdit(
            .setGroupSearchingEnabled(
                groupID: groupID,
                value: excluded ? .disabled : .enabled
            )
        )
    }

    func saveHandlingError() async {
        do {
            try await save()
        } catch {
            saveError = DatabaseSaveError(error)
        }
    }

    func clearSaveError() {
        saveError = nil
    }

#if os(iOS)
    func reconnectGoogleDrive(_ reconnect: (DatabaseReference) async throws -> DatabaseReference) async throws {
        let reference = databaseReference
        let cycle = lockCycleID
        guard sessionState == .unlocked, reference.cloudProviderKind == .googleDrive,
              let original = reference.cloudSyncMetadata else { return }

        let updated = try await reconnect(reference)
        try Task.checkCancellation()
        guard sessionState == .unlocked, lockCycleID == cycle, databaseReference.id == reference.id,
              updated.id == reference.id, let current = databaseReference.cloudSyncMetadata,
              let verified = updated.cloudSyncMetadata,
              current.provider == original.provider, current.accountId == original.accountId,
              current.fileId == original.fileId, current.keyEpoch == original.keyEpoch,
              databaseReference.lastMasterKeyChangeAt == reference.lastMasterKeyChangeAt,
              verified.provider == original.provider, verified.accountId == original.accountId,
              verified.fileId == original.fileId, verified.keyEpoch == original.keyEpoch,
              updated.lastMasterKeyChangeAt == reference.lastMasterKeyChangeAt,
              verified.lastSyncIssue == nil else { return }

        if needsGoogleDriveReconnect {
            databaseReference.updateCloudSyncMetadata { $0.lastSyncIssue = nil }
        }
        if cloudSyncNeedsReconnect { cloudSyncBannerText = nil }
        if case .failed(let message) = cloudSyncOutcome, Self.isCloudReconnectMessage(message) {
            cloudSyncOutcome = nil
        }
        if saveError == .writeScopeRequired || saveError == .notAuthenticated { clearSaveError() }
    }
#endif

    func presentSaveError(_ error: Error) {
        saveError = DatabaseSaveError(error)
    }

    /// Requests presenting the entry editor for the currently visible group.
    /// Used by the macOS menu-bar New Entry command.
    func requestNewEntry() {
        guard case .unlocked = sessionState, isReadOnly == false else { return }
        workspace.request(.newEntry)
    }

    /// Requests presenting the new-group sheet under the selected group. Used
    /// by the macOS menu-bar New Group command.
    func requestNewGroup() {
        guard case .unlocked = sessionState, isReadOnly == false else { return }
        workspace.request(.newGroup)
    }

    /// Requests opening the entry editor on the current selection. Used by the
    /// macOS menu-bar Edit Entry command.
    func requestEntryEdit() {
        guard canEditSelectedEntry else { return }
        workspace.request(.editEntry)
    }

    /// Requests the delete confirmation for the current selection. Used by the
    /// macOS menu-bar Delete command; the workspace raises the same alert the
    /// row context menus use, so a menu-bar delete never bypasses it.
    func requestDeleteSelection() {
        guard deletableSelection != nil else { return }
        workspace.request(.deleteSelection)
    }

    /// Whether the macOS Edit Entry command applies right now.
    var canEditSelectedEntry: Bool {
        guard case .unlocked = sessionState, isReadOnly == false, sessionKey != nil else { return false }
        guard let selectedEntryID = workspace.commandEntryID else { return false }
        return entry(withID: selectedEntryID) != nil
    }

    /// What the macOS Delete command would act on: the picked entries while
    /// several are picked, else the selected entry when there is one,
    /// otherwise the selected group. Sidebar and content selection are
    /// mutually exclusive in practice — selecting a group clears the entry
    /// selection — so the entry-first order matches what the user is looking at.
    enum SelectionDeletionTarget: Equatable {
        case entry(UUID)
        case group(UUID)
        /// Picked entries outside the recycle bin, recycled together.
        case entries(Set<UUID>)
    }

    var deletableSelection: SelectionDeletionTarget? {
        guard case .unlocked = sessionState, isReadOnly == false else { return nil }
        // Never the entry or group left selected underneath the picks.
        if let picked = workspace.entrySelection {
            let recyclable = picked.filter { entry(withID: $0) != nil && isEntryInRecycleBin(entryID: $0) == false }
            return recyclable.isEmpty ? nil : .entries(recyclable)
        }
        if let selectedEntryID = workspace.selectedEntryID, entry(withID: selectedEntryID) != nil {
            return .entry(selectedEntryID)
        }
        if let selectedGroupID = workspace.selectedGroupID,
           group(withID: selectedGroupID) != nil,
           isGroupProtectedFromDeletion(groupID: selectedGroupID) == false {
            return .group(selectedGroupID)
        }
        return nil
    }

    /// `cause` defaults to the deferred request's, else `.manual` or `.system`.
    /// It is recorded only when an open session locks, so a cancelled or
    /// failed attempt keeps the cause the window was already showing.
    func lock(manuallyTriggered: Bool = false, preservingClipboard: Bool = false, cause: LockCause? = nil) {
        let signpost = PerformanceSignpost.begin(.lock)
        defer { signpost.end() }
        if isSessionOpen {
            lastLockCause = resolvedLockCause(cause, manuallyTriggered: manuallyTriggered)
        }
        activeCloudMergeContext?.revoke()
        secretAccess.invalidate()
        cancelInactivityTimer()
        hardwareKeyTask?.cancel()
        hardwareKeyTask = nil
        isAwaitingHardwareKey = false
        activeUnlockAttempt = nil
        unlockAttemptBackgroundedAt = nil
        backgroundEnteredAt = nil
        if manuallyTriggered {
            didManuallyLock = true
        }
        // Only iOS backgrounding sets `preservingClipboard`: the user is
        // switching apps to paste, so scrubbing there made every copy arrive
        // empty (#34). iOS bounds the secret anyway via `.localOnly` and, unless
        // the clear timeout is Never, the expiration date `ClipboardService.copy` stamps on. Every other lock
        // means the user walked away, so those still scrub — which matters most
        // on macOS, where neither flag exists (`KeeForgeMac/SECURITY.md`).
        if preservingClipboard == false {
            ClipboardService.clearOwnedContents()
        }
        beginNewLockCycle()
        isReplacingOpenDatabase = false
        canRemoveMissingDocumentsFile = false
        sessionState = .locked
        rootGroup = nil
        openedFormatVersion = nil
        compositeKey = nil
        sessionKey = nil
        sessionKeyFileData = nil
        sessionUsesHardwareKey = false
        masterKeyComposition = nil
        quickUnlockItemHoldsSessionKey = false
        unlockedMeta = nil
        binaryPool = nil
        draft = nil
        sortedEntryOrders.removeAll()
        sortedGroupOrders.removeAll()
        listPasswordStrengths.removeAll()
        customIconImages.removeAll()
        credentialStoreShowsDraft = false
        openTimeSHA512 = nil
        LocalDatabaseSaver.SessionHeaderStore.forget(databaseID: databaseReference.id)
        AttachmentPreviewFileStore.clear(owner: attachmentPreviewOwnerID)
        saveError = nil
        saveConflict = nil
        mergeFailure = nil
        mergeSummaryMessage = nil
        hasPendingUploadConflict = false
        cloudKeyCheck.sessionDidLock()
        driveUploadRecoveryIssue = nil
        conflictedPendingUploadSHA512s = []
        pendingUploadMergeFailure = nil
        pendingLockRequest = nil
        unsavedEditorIDs.removeAll()
        openEditorIDs.removeAll()
        visibleCloudSyncProgressID = nil
        cloudSyncProgress = nil
        cloudSyncBannerText = nil
        resetCloudSyncStatus()
        unlockStatusMessage = databaseReference.isCloudBacked
            ? Self.syncStatusMessage(for: databaseReference)
            : Self.decryptingStatusMessage
        searchText = ""
        workspace.resetForLock()
        #if os(macOS)
        grantPendingWindowCloseIfNeeded()
        NotificationCenter.default.post(name: MacLockMonitor.sessionDidLockNotification, object: nil)
        #endif
    }

    /// The file on this device was replaced under a key this session does not have.
    func lockAfterKeyCheck() {
        refreshDatabaseReference()
        lock(manuallyTriggered: true)
    }

    func lockForDatabaseTransition() {
        lockRequest(force: isSessionOpen == false, manuallyTriggered: true)
    }

    /// With no `cause`, a request completing a deferred one (Lock and Discard,
    /// a failed resume authentication) keeps that request's cause.
    func lockRequest(
        force: Bool = false,
        manuallyTriggered: Bool = false,
        preservingClipboard: Bool = false,
        cause: LockCause? = nil
    ) {
        // A lock that unsaved work defers still ends the grace period.
        secretAccess.invalidate()
        let cause = resolvedLockCause(cause, manuallyTriggered: manuallyTriggered)
        guard isSessionOpen else {
            if force {
                lock(manuallyTriggered: manuallyTriggered, preservingClipboard: preservingClipboard, cause: cause)
            }
            return
        }

        if force {
            discardDraftAndLock(manuallyTriggered: manuallyTriggered, preservingClipboard: preservingClipboard, cause: cause)
            return
        }

        // Only the editor can save or discard its own fields, so it goes first.
        if hasUnsavedEditor {
            pendingLockRequest = PendingLockRequest(manuallyTriggered: manuallyTriggered, reason: .openEditor, cause: cause)
            return
        }

        // A reload in flight is already discarding the draft.
        if isDirty == false || isReplacingOpenDatabase {
            discardDraftAndLock(manuallyTriggered: manuallyTriggered, preservingClipboard: preservingClipboard, cause: cause)
            return
        }

        // A dirty draft defers the lock so the user can choose whether to lose
        // it. Automatic requests require device-owner authentication before
        // the unlocked session can resume.
        pendingLockRequest = PendingLockRequest(manuallyTriggered: manuallyTriggered, reason: .draft, cause: cause)
    }

    private func resolvedLockCause(_ cause: LockCause?, manuallyTriggered: Bool) -> LockCause {
        cause ?? pendingLockRequest?.cause ?? (manuallyTriggered ? .manual : .system)
    }

    var hasUnsavedEditor: Bool {
        unsavedEditorIDs.isEmpty == false
    }

    private var isSessionOpen: Bool {
        if case .unlocked = sessionState { return true }
        return isReplacingOpenDatabase
    }

    /// Called by editors as their form dirties and again as they go away.
    func setEditorHasUnsavedChanges(_ hasUnsavedChanges: Bool, editorID: UUID) {
        if hasUnsavedChanges {
            unsavedEditorIDs.insert(editorID)
        } else {
            unsavedEditorIDs.remove(editorID)
        }
    }

    /// Called as an editor opens and closes. A newer cloud copy waits for the last one to close.
    func setEditorIsOpen(_ isOpen: Bool, editorID: UUID) {
        if isOpen {
            openEditorIDs.insert(editorID)
        } else if openEditorIDs.remove(editorID) != nil, openEditorIDs.isEmpty {
            adoptWaitingCloudUpdate()
        }
    }

    /// Re-drives a request the editor was holding, once it has saved into the
    /// draft or discarded. Re-defers if that save failed and left it dirty.
    func resumeLockRequest(_ request: PendingLockRequest) {
        pendingLockRequest = nil
        lockRequest(manuallyTriggered: request.manuallyTriggered, cause: request.cause)
    }

    /// Workspace prompt action: retry the failed write, then lock. A second
    /// failure re-defers, leaving Discard and Keep Editing on offer.
    func saveAndLockAfterLockRequest() async {
        guard let request = pendingLockRequest, request.reason == .draft else { return }
        let cycle = lockCycleID
        pendingLockRequest = nil
        isSavingBeforeLock = true
        defer { isSavingBeforeLock = false }
        await saveHandlingError()
        guard lockCycleID == cycle, sessionState == .unlocked else { return }
        lockRequest(manuallyTriggered: request.manuallyTriggered, cause: request.cause)
    }

    /// A lock was asked for and has neither completed nor been cancelled: it
    /// waits on unsaved work, on a window-close or quit prompt, or on the save
    /// that precedes it.
    var isLockPending: Bool {
        if pendingLockRequest != nil || isSavingBeforeLock {
            return true
        }
        #if os(macOS)
        return isWindowClosePending
        #else
        return false
        #endif
    }

    #if os(macOS)
    /// What the Mac window delegate has to do about a close it is holding.
    enum WindowCloseDecision: Equatable {
        /// Nothing is unsaved: the window adapter may commit and lock this session.
        case close
        /// An open editor owns the decision, and is now showing the prompt it
        /// already has for a deferred lock. The close waits for
        /// `onWindowCloseGranted`.
        case waitForEditorPrompt
        /// A write of any kind is in flight, locked or not. The caller waits
        /// for it and asks again, unless a settings write failed.
        case waitForSave
        /// A write that already failed is still unsaved. The caller asks,
        /// because unlike the editor's fields it can drive the retry itself.
        case promptForUnsavedDraft
    }

    /// Fired when a close that was waiting on unsaved work may commit: the
    /// vault locked with nothing left unsaved behind it.
    @ObservationIgnored var onWindowCloseGranted: (() -> Void)?

    /// Set for as long as a window close is waiting on an answer, so the lock
    /// that answers it can let the window go.
    private var isWindowClosePending = false

    /// Called before a window close commits; the adapter locks this session on commit.
    func requestWindowClose() -> WindowCloseDecision {
        if isSaving { return .waitForSave }
        guard case .unlocked = sessionState else { return .close }

        // Only the editor can save or discard its own fields, so it prompts.
        if hasUnsavedEditor {
            isWindowClosePending = true
            lockRequest(manuallyTriggered: true)
            return .waitForEditorPrompt
        }

        guard isDirty else { return .close }

        isWindowClosePending = true
        return .promptForUnsavedDraft
    }

    /// Save, chosen in the close prompt: retry the write that failed, then
    /// lock. A second failure re-defers to the workspace prompt with the close
    /// still waiting on it, exactly as `saveAndLockAfterLockRequest()` does.
    func saveAndCloseWindow() async {
        guard isWindowClosePending else { return }
        await saveHandlingError()
        guard isWindowClosePending else { return }
        lockRequest(manuallyTriggered: true)
    }

    /// Don't Save, chosen in the close prompt.
    func discardAndCloseWindow() {
        guard isWindowClosePending else { return }
        lockRequest(force: true, manuallyTriggered: true)
    }

    /// Cancel, chosen in the close prompt or in whichever prompt the close was
    /// waiting on: the window stays open and the session is untouched.
    func cancelWindowClose() {
        onWindowCloseGranted = nil
        isWindowClosePending = false
    }

    /// A quit asking about this session's unsaved work holds it as a window
    /// close prompt does, until the quit ends.
    func holdForQuitPrompt() {
        isWindowClosePending = true
    }

    /// A quit that did not go ahead lets go; a window close still waiting keeps its hold.
    func releaseQuitHold() {
        guard onWindowCloseGranted == nil else { return }
        isWindowClosePending = false
    }

    private func grantPendingWindowCloseIfNeeded() {
        guard isWindowClosePending else { return }
        isWindowClosePending = false
        onWindowCloseGranted?()
    }
    #endif

    func continueEditingAfterLockRequest() async {
        guard let pendingLockRequest else { return }
        let cycle = lockCycleID
        let cancellationID = lockRequestCancellationID

        if pendingLockRequest.requiresAuthenticationToContinueEditing {
            // Unavailable authentication is not a pass: finish the lock.
            guard deviceOwnerAuthAvailabilityCheck() else {
                lockRequest(force: true)
                return
            }

            do {
                try await secretAccess.authenticate(reason: String(localized: "Unlock Database"))
            } catch {
                // Another trigger may have replaced the request during the prompt; it still stands.
                guard lockCycleID == cycle, lockRequestCancellationID == cancellationID,
                      self.pendingLockRequest != nil else { return }
                lockRequest(force: true)
                return
            }
        }

        guard lockCycleID == cycle, lockRequestCancellationID == cancellationID,
              self.pendingLockRequest == pendingLockRequest else { return }
        cancelLockRequest()
    }

    private func cancelLockRequest() {
        lockRequestCancellationID += 1
        pendingLockRequest = nil
        #if os(macOS)
        // Keep Editing is also the Cancel of a window close waiting on this
        // prompt: the window stays open.
        cancelWindowClose()
        #endif
        resetInactivityTimer()
    }

    /// Drops the draft a save just wrote. While the draft still holds the
    /// saved snapshot's own tree and `rootGroup` is that save's copy of it,
    /// the derived state already describes the tree left showing.
    private func clearDraft(saved snapshot: DatabaseDraft, as savedRoot: KPGroup) {
        guard let draft else { return }
        skipsNextDraftRebuild = rootGroup === savedRoot && draft.hasSameCurrentTree(as: snapshot)
        self.draft = nil
        skipsNextDraftRebuild = false
    }

    /// The draft goes with the session: `lock()` clears it with `saveConflict`
    /// and `mergeFailure`. Unlike `discardDraft()` this republishes nothing on
    /// the main actor, so a lock (iOS backgrounding included) takes no
    /// list or owner lock; only a draft the credential store shows is put
    /// right, off the main actor.
    private func discardDraftAndLock(manuallyTriggered: Bool, preservingClipboard: Bool, cause: LockCause?) {
        revokePendingCloudRekey()
        republishSavedIdentitiesReplacingDraft()
        lock(manuallyTriggered: manuallyTriggered, preservingClipboard: preservingClipboard, cause: cause)
    }

    /// Discard, chosen while the session stays unlocked.
    func discardDraft() {
        revokePendingCloudRekey()
        draft = nil
        saveConflict = nil
        mergeFailure = nil
        refreshCredentialStoreForCurrentTreeIfNeeded()
        adoptWaitingCloudUpdate()
    }

    func save() async throws {
        revokePendingCloudRekey()
        do {
            try await saveDraft()
        } catch let warning as CloudSaveRecoveryWarning {
            throw warning
        } catch let warning as SaveDurabilityWarning {
            throw warning
        } catch let warning as SaveUnknownOutcomeWarning {
            throw warning
        } catch let warning as SaveBookkeepingWarning {
            throw warning
        } catch {
            lastSaveAttemptFailed = true
            throw error
        }
        // An unsaved edit makes `mergePendingLocalSaves` wait; this save is
        // what it was waiting for.
        await mergePendingLocalSaves()
    }

    private func saveDraft() async throws {
        if isReadOnly {
            throw SaveError.databaseIsReadOnly
        }

        guard case .unlocked = sessionState else { return }
        // Reentry guard: `isDirty` stays true for the whole in-flight save, so
        // a repeated ⌘S would start a second one racing the same open-time SHA
        // and rev, losing into an unearned conflict dialog. Silent no-op — the
        // in-flight save is already doing what the caller asked for.
        guard isSaving == false else { return }
        guard let draft else { return }
        guard draft.isDirty else { return }
        guard let compositeKey else {
            throw SaveError.saveContextUnavailable
        }

        let followsSaveError = lastSaveAttemptFailed || saveError != nil || saveConflict != nil
        let signpost = PerformanceSignpost.begin(.save)
        defer { signpost.end() }
        let cloudKeyAction = databaseReference.isCloudBacked ? UUID() : nil
        if let cloudKeyAction {
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = cloudKeyAction
        }
        defer {
            if let cloudKeyAction, keyCommitPublicationActionID == cloudKeyAction { keyCommitPublicationActionID = nil }
        }
        isSaving = true
        saveError = nil
        saveConflict = nil
        defer {
            isSaving = false
        }

        // An edit can land while the upload below is in flight: `applyEntryEdit`
        // has no reentry guard, so `self.draft` keeps growing past the snapshot
        // being written while the edit's own follow-up save no-ops on
        // `isSaving`. Clearing the draft unconditionally on completion would
        // silently discard those edits, so each pass writes a snapshot and the
        // loop goes around again if the draft grew behind it — the grown draft
        // contains the saved edits plus the new ones, so re-saving it whole is
        // correct.
        try await refreshSameEpochKeyFilePreference()
        guard let currentDraft = self.draft else { return }
        var snapshot = currentDraft
        while true {
            guard let openTimeSHA512 else {
                throw SaveError.saveContextUnavailable
            }

            // The awaits below outlast a lock: applying their result to a locked
            // session would resurrect `rootGroup`/`unlockedMeta` behind the lock
            // screen. Same guard shape as `refreshCredentialStoreIfStillUnlocked`.
            let expectedLockCycleID = lockCycleID

            let authority = cloudKeyAction.map { CloudSaveAuthority(reference: databaseReference, actionID: $0,
                cycle: expectedLockCycleID, ticket: CloudDatabaseSaver.SaveTicket()) }
            let saveResult: SaveResult
            switch databaseReference.source {
            case .local:
                saveResult = try await localSaveOperation(
                    snapshot,
                    databaseReference,
                    compositeKey,
                    openTimeSHA512,
                    nil,
                    nil,
                    nil
                )
            case .cloud:
                saveResult = try await CloudDatabaseSaver.$saveTicket.withValue(authority?.ticket) { try await cloudSaveOperation(
                    snapshot,
                    databaseReference,
                    compositeKey,
                    openTimeSHA512,
                    nil,
                    databaseReference.expectedCloudRevision,
                    nil,
                    nil
                ) }
            }

            // Locked while the save was in flight: the bytes did reach storage,
            // and the next unlock reads them back, so there is nothing to apply
            // here.
            guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }

            switch saveResult {
            case .saved(let newSHA512, let expressKey, let localCommit),
                 .committedWithoutConfirmedDurability(let newSHA512, let expressKey, let localCommit, _):
                if !databaseReference.isCloudBacked { replaceExpressUnlockKeyAfterSave(with: expressKey, sha512: newSHA512) }
                rememberCommittedCiphertext(localCommit)
                let savedRoot = snapshot.rootGroup
                rootGroup = savedRoot
                unlockedMeta = snapshot.meta
                binaryPool = snapshot.binaryPoolFields.map(BinaryPool.init(rawFields:)) ?? binaryPool
                self.openTimeSHA512 = newSHA512
                saveConflict = nil
                saveError = nil
                if let cloudKeyAction {
                    try await publishCloudExpressKeyAfterSave(expressKey, sha512: newSHA512, actionID: cloudKeyAction, authority: authority)
                    guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }
                }
                refreshDatabaseReference()
                populateCredentialStoreIfNeeded(root: savedRoot, skippingUnchangedPublication: true)
                // The saver drops pending uploads this save already contains.
                refreshPendingUploadConflict()

                if saveResult.hasUnconfirmedDurability {
                    if self.draft?.pendingEdits == snapshot.pendingEdits { clearDraft(saved: snapshot, as: savedRoot) }
                    lastSaveAttemptFailed = false
                    if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                    throw SaveDurabilityWarning(scope: saveResult.warningScope)
                }

                guard let grown = self.draft, grown.pendingEdits != snapshot.pendingEdits else {
                    clearDraft(saved: snapshot, as: savedRoot)
                    lastSaveAttemptFailed = false
                    ReviewPromptService.noteSuccessfulSave(followsError: followsSaveError)
                    return
                }
                // A replaced-but-pristine draft (edits discarded mid-save) has
                // nothing to write; keep it rather than clearing state the user
                // just chose.
                guard grown.isDirty else {
                    lastSaveAttemptFailed = false
                    ReviewPromptService.noteSuccessfulSave(followsError: followsSaveError)
                    return
                }
                snapshot = grown
            case .indeterminate(let scope):
                if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                throw SaveUnknownOutcomeWarning(scope: scope)
            case .conflict(let remoteSHA512, let remoteData):
                let requiresRecovery = await localConflictRequiresRecovery()
                guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }
                saveConflict = SaveConflict(remoteSHA512: remoteSHA512, remoteData: remoteData,
                    requiresLocalRecovery: requiresRecovery)
                lastSaveAttemptFailed = true
                return
            }
        }
    }

    /// Re-encrypts the unlocked database under a new master key (password
    /// and/or key file) while preserving cipher and KDF cost settings.
    ///
    /// `newKeyFileBookmarkData`/`newKeyFileFilename` describe the database's
    /// key-file association after the change — pass the current values to keep
    /// an existing key file, nil to remove it. A conflict with concurrent
    /// changes aborts cleanly (`RekeyError.conflict`) with the file and the
    /// session untouched.
    func changeMasterKey(
        newPassword: String?,
        newKeyFileData: Data?,
        newKeyFileBookmarkData: Data?,
        newKeyFileFilename: String?
    ) async throws {
        revokePendingCloudRekey()
        try await reconcileOwnBookmarkBeforeMutation()
        // A pending local save is ciphertext under the old key: it has to be
        // in the file before the key changes, or it can never be merged.
        let pendingMerge = await mergePendingLocalSaves()
        let databaseID = databaseReference.id
        // The owner flock can wait on file-provider IO; keep it off the main actor.
        let hasPendingLocalSaves = await Task.detached { PendingLocalSaveStore.hasSaves(for: databaseID) }.value
        guard case .unlocked = sessionState, let compositeKey, let openTimeSHA512, databaseReference.id == databaseID else {
            throw RekeyError.sessionUnavailable
        }
        guard isReadOnly == false else {
            throw RekeyError.databaseIsReadOnly
        }
        guard isSaving == false else {
            throw RekeyError.saveInProgress
        }
        guard draft == nil || draft?.isDirty == false else {
            throw RekeyError.unsavedChanges
        }
        guard newPassword?.isEmpty == false || newKeyFileData != nil else {
            throw RekeyError.missingKeyComponent
        }
        // Pending upload markers hold ciphertext under the old key; draining
        // them after a rekey would resurrect it on the remote.
        if databaseReference.isCloudBacked, pendingUploadMarkerCheck(databaseReference) {
            throw RekeyError.pendingUploadsExist
        }
        guard hasPendingLocalSaves == false else {
            // A save the changed file is holding up is a conflict to reload
            // out of, not something to wait for.
            if pendingMerge == .fileChangedSinceOpen { throw RekeyError.conflict }
            throw PendingLocalSaveStore.OwnershipError.recoveryRequired
        }

        let newCompositeKey = try KDBXCrypto.compositeKey(
            password: newPassword,
            keyFileData: newKeyFileData
        )
        let workingDraft = try makeWorkingDraft()

        let expectedLockCycleID = lockCycleID
        let association = PendingLocalSaveStore.KeyFileAssociation(bookmarkData: newKeyFileBookmarkData,
            filename: newKeyFileFilename, changedAt: nowProvider())

        let actionID = UUID()
        keyCommitPublicationPermit?.close()
        keyCommitPublicationActionID = actionID
        isSaving = true
        saveError = nil
        var succeeded = false
        defer {
            if keyCommitPublicationActionID == actionID && pendingCloudRekey == nil {
                keyCommitPublicationPermit?.close()
                keyCommitPublicationPermit = nil
                keyCommitPublicationActionID = nil
            }
            if !succeeded { failedSettingsWriteCount += 1 }
            isSaving = false
            refreshPendingUploadState()
        }

        try await refreshSameEpochKeyFilePreference()
        guard expectedLockCycleID == lockCycleID, keyCommitPublicationActionID == actionID,
              case .unlocked = sessionState else { throw RekeyError.sessionUnavailable }
        let cloudKeyChange = PendingUploadQueue.KeyChange(keyFileBookmarkData: newKeyFileBookmarkData, keyFileFilename: newKeyFileFilename)
        let legacyCleanupReference = databaseReference
        if databaseReference.isCloudBacked {
            let ticket = CloudDatabaseSaver.RekeyTicket { [weak self] in
                Task { @MainActor [weak self] in await self?.finishPendingCloudRekey() }
            }
            pendingCloudRekey = PendingCloudRekey(ticket: ticket, actionID: actionID, cycle: expectedLockCycleID,
                original: databaseReference, baselineSHA: openTimeSHA512, change: cloudKeyChange, key: newCompositeKey,
                keyFileData: newKeyFileData, hadStoredKey: storedKeyPresenceCheck(databaseReference))
        }
        let saveResult: SaveResult
        do {
            switch databaseReference.source {
            case .local:
                saveResult = try await PendingLocalSaveStore.$keyFileAssociation.withValue(association) {
                    try await localSaveOperation(
                    workingDraft,
                    databaseReference,
                    compositeKey,
                    openTimeSHA512,
                    nil,
                    newCompositeKey,
                    nil
                    )
                }
            case .cloud:
                saveResult = try await CloudDatabaseSaver.$keyChange.withValue(cloudKeyChange) {
                    try await CloudDatabaseSaver.$rekeyTicket.withValue(pendingCloudRekey?.ticket) {
                    try await cloudSaveOperation(
                    workingDraft,
                    databaseReference,
                    compositeKey,
                    openTimeSHA512,
                    nil,
                    databaseReference.expectedCloudRevision,
                    newCompositeKey,
                    nil
                )
                    }
                }
            }
        } catch {
            if let pending = pendingCloudRekey, pending.actionID == actionID, !Task.isCancelled,
               pending.ticket.payloadSHA != nil,
               (pending.ticket.isCompleted || ((try? PendingUploadQueue.readJournal(for: pending.original.id))?.contains {
                   $0.id == pending.ticket.operationID && $0.marker.confirmedAt != nil && $0.marker.keyChange == pending.change
                       && $0.marker.intendedPayloadSHA512 == pending.ticket.payloadSHA
               } == true) || pending.ticket.isCompleted) {
                if pending.cycle == lockCycleID, keyCommitPublicationActionID == actionID, case .unlocked = sessionState {
                    masterKeyComposition = nil
                }
                Task { @MainActor [weak self] in await self?.finishPendingCloudRekey() }
            } else {
                pendingCloudRekey = nil
            }
            throw error
        }
        pendingCloudRekey = nil

        switch saveResult {
        case .saved(let newSHA512, _, let localCommit),
             .committedWithoutConfirmedDurability(let newSHA512, _, let localCommit, _):
            // Preserve this session's known ciphertext even when registry publication is unavailable.
            if !databaseReference.isCloudBacked, let localCommit,
               localCommit.databaseID == databaseReference.id, localCommit.sha512 == newSHA512,
               localCommit.encryptedSnapshot != nil,
               case .masterKeyChange(let installedAssociation?) = localCommit.purpose,
               installedAssociation == association, expectedLockCycleID == lockCycleID,
               keyCommitPublicationActionID == actionID, case .unlocked = sessionState {
                rememberCommittedCiphertext(localCommit)
                self.compositeKey = newCompositeKey
                masterKeyComposition = MasterKeyComposition(hasPassword: newPassword?.isEmpty == false, hasKeyFile: newKeyFileData != nil)
                sessionKeyFileData = newKeyFileData
                self.openTimeSHA512 = newSHA512
                databaseReference.keyFileBookmarkData = installedAssociation.bookmarkData
                databaseReference.keyFileFilename = installedAssociation.filename
                databaseReference.lastMasterKeyChangeAt = installedAssociation.changedAt
                quickUnlockItemHoldsSessionKey = false
            }
            // Keychain and reference reflect the on-disk file, so they update
            // even if the session locked mid-flight; the in-memory secrets must
            // not resurrect behind the lock screen. The express item belonged
            // to the old key; the next unlock or save stores one again.
            let storedNewKey: Bool
            if databaseReference.isCloudBacked {
                if expectedLockCycleID == lockCycleID, keyCommitPublicationActionID == actionID, case .unlocked = sessionState {
                    self.compositeKey = newCompositeKey
                    self.openTimeSHA512 = newSHA512
                    sessionKeyFileData = newKeyFileData
                    databaseReference.keyFileBookmarkData = newKeyFileBookmarkData
                    databaseReference.keyFileFilename = newKeyFileFilename
                    quickUnlockItemHoldsSessionKey = false
                }
                let expectedCloud = databaseReference.cloudSyncMetadata
                let id = databaseReference.id
                let current = try await CoordinatedFileReader.performBlocking(timeout: keyCommitPublicationTimeout) {
                    DatabaseListStore.databases.first { $0.id == id }
                }
                guard let current, current.cloudSyncMetadata?.keyEpoch == cloudKeyChange.epoch,
                      current.cloudSyncMetadata?.provider == expectedCloud?.provider,
                      current.cloudSyncMetadata?.accountId == expectedCloud?.accountId,
                      current.cloudSyncMetadata?.fileId == expectedCloud?.fileId,
                      current.keyFileBookmarkData == newKeyFileBookmarkData, current.keyFileFilename == newKeyFileFilename else {
                    throw SaveAssociationWarning(reason: .authorityChanged)
                }
                if expectedLockCycleID == lockCycleID, keyCommitPublicationActionID == actionID, case .unlocked = sessionState {
                    databaseReference.lastMasterKeyChangeAt = current.lastMasterKeyChangeAt
                    if let observed = current.cloudSyncMetadata { databaseReference.updateCloudSyncMetadata { $0 = observed } }
                }
                let saveExpress = expressUnlockKeySaveOperation
                let hasStoredKey = storedKeyPresenceCheck
                let storeKey = storedKeyStoreOperation
                let deleteKey = storedKeyDeleteOperation
                do {
                    let publication: (stored: Bool, hadStoredKey: Bool) = try await publishCloudKeyEffect(reference: current, sha512: newSHA512, actionID: actionID,
                        cleanup: { result in
                            if result.hadStoredKey { _ = DatabaseListStore.clearLegacyKeychainFilename(for: current) }
                        }) {
                            saveExpress(nil, current)
                            return Self.refreshStoredCompositeKeyItemsAfterRekey(newCompositeKey, reference: current,
                                hasStoredKey: hasStoredKey, storeKey: storeKey, deleteKey: deleteKey)
                        }
                    storedNewKey = publication.stored
                } catch { localPublicationFailure("cloud-rekey-key-publication", error); throw CloudSaveRecoveryWarning() }
            } else {
                guard let localCommit else { throw SaveAssociationWarning(reason: .authorityChanged) }
                let expected = databaseReference
                let publication: (stored: Bool, hadStoredKey: Bool)
                let saveExpressKey = expressUnlockKeySaveOperation
                let hasStoredKey = storedKeyPresenceCheck
                let storeKey = storedKeyStoreOperation
                let deleteKey = storedKeyDeleteOperation
                do {
                    publication = try await publishLocalKeyCommit(reference: expected, receipt: localCommit, actionID: actionID,
                        cleanup: { result in
                            if result.hadStoredKey { _ = DatabaseListStore.clearLegacyKeychainFilename(for: legacyCleanupReference) }
                        }) {
                            saveExpressKey(nil, expected)
                            return Self.refreshStoredCompositeKeyItemsAfterRekey(newCompositeKey, reference: expected,
                                hasStoredKey: hasStoredKey, storeKey: storeKey, deleteKey: deleteKey)
                        }
                } catch {
                    localPublicationFailure("rekey-key-publication", error)
                    throw SaveAssociationWarning(reason: .authorityChanged)
                }
                storedNewKey = publication.stored
            }
            let associationSaved: Bool
            var associationUnconfirmed = false
            var ownerResolution = PendingLocalSaveStore.ResolutionOutcome.resolved
            if let localCommit {
                let ref = databaseReference
                let storageIO = pendingLocalStorageIO
                let publication = await Task.detached {
                    DatabaseListStore.publishKeyFileAssociation(for: ref.id, operationID: localCommit.operationID, association: association, expectedTarget: localCommit.installedTarget)
                }.value
                if case .durable(let proof) = publication {
                    associationSaved = true
                    ownerResolution = await Task.detached {
                        (try? LocalDatabaseSaver.settleInstalledKeyChange(localCommit, reference: ref,
                            associationProof: proof, io: storageIO)) ?? .retainedForRecovery
                    }.value
                } else { associationSaved = false; ownerResolution = .retainedForRecovery }
                let refreshed = await Task.detached { DatabaseListStore.databases.first { $0.id == ref.id } }.value
                guard keyCommitPublicationActionID == actionID else { throw SaveAssociationWarning(reason: .authorityChanged) }
                let current = refreshed ?? ref
                do {
                    _ = try await publishLocalKeyCommit(reference: current, receipt: localCommit, actionID: actionID) { true }
                } catch {
                    localPublicationFailure("rekey-post-association-authority", error)
                    throw SaveAssociationWarning(reason: .authorityChanged)
                }
                databaseReference = current
                databaseReference.keyFileBookmarkData = association.bookmarkData
                databaseReference.keyFileFilename = association.filename
                databaseReference.lastMasterKeyChangeAt = association.changedAt
            } else if databaseReference.isCloudBacked {
                let current = DatabaseListStore.databases.first { $0.id == databaseReference.id }
                associationSaved = current?.cloudSyncMetadata?.keyEpoch == cloudKeyChange.epoch
                    && current?.keyFileBookmarkData == newKeyFileBookmarkData && current?.keyFileFilename == newKeyFileFilename
                if let current { databaseReference = current }
            } else {
                let outcome = persistKeyFileAssociation(bookmarkData: newKeyFileBookmarkData,
                    filename: newKeyFileFilename, changedAt: association.changedAt)
                associationSaved = outcome == .saved
                associationUnconfirmed = outcome == .publishedWithoutConfirmedDurability
            }
            if expectedLockCycleID == lockCycleID {
                rememberCommittedCiphertext(localCommit)
                self.masterKeyComposition = MasterKeyComposition(hasPassword: newPassword?.isEmpty == false, hasKeyFile: newKeyFileData != nil)
                self.compositeKey = newCompositeKey
                sessionKeyFileData = newKeyFileData
                quickUnlockItemHoldsSessionKey = storedNewKey
                self.openTimeSHA512 = newSHA512
                // Edits can land while the rekey save is in flight (the sheet
                // is dismissible); their own save() no-ops on `isSaving`, so
                // flush them here under the new key. The task starts after
                // this function's defer resets `isSaving`.
            }
            if associationSaved == false { throw SaveAssociationWarning(durabilityUnconfirmed: saveResult.hasUnconfirmedDurability || associationUnconfirmed) }
            if saveResult.hasUnconfirmedDurability { if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                    throw SaveDurabilityWarning(scope: saveResult.warningScope) }
            if ownerResolution != .resolved { throw SaveBookkeepingWarning() }
            succeeded = true
            if expectedLockCycleID == lockCycleID, draft?.isDirty == true {
                Task { await self.saveHandlingError() }
            }
        case .indeterminate(let scope):
            // Without an installed receipt this callback has no authority over keys another session may have changed.
            quickUnlockItemHoldsSessionKey = false
            if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                throw SaveUnknownOutcomeWarning(scope: scope)
        case .conflict:
            throw RekeyError.conflict
        }
    }

    private func publishLocalKeyCommit<T: Sendable>(
        reference: DatabaseReference, receipt: PendingLocalSaveStore.CommitReceipt, actionID: UUID,
        cleanup: @escaping @Sendable (T) -> Void = { _ in }, _ effect: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard keyCommitPublicationActionID == actionID else { throw SaveAssociationWarning(reason: .authorityChanged) }
        let permit = DatabaseListStore.KeyCommitPublicationPermit(actionID: actionID, lockCycleID: lockCycleID)
        keyCommitPublicationPermit = permit
        defer { if keyCommitPublicationPermit === permit { keyCommitPublicationPermit = nil } }
        let io = keyCommitPublicationIO
        let result = try await CoordinatedFileReader.performBlocking(timeout: keyCommitPublicationTimeout, onInterruption: { permit.close() }) {
            defer { io.didFinish(); permit.finishWorker() }
            let result = try DatabaseListStore.withLocalKeyCommitPublication(for: reference, receipt: receipt, permit: permit, io: io, effect)
            cleanup(result)
            return result
        }
        guard keyCommitPublicationActionID == permit.actionID else { throw SaveAssociationWarning(reason: .authorityChanged) }
        return result
    }

    private func revokePendingCloudRekey() {
        guard let pending = pendingCloudRekey else { return }
        pendingCloudRekey = nil
        if keyCommitPublicationActionID == pending.actionID {
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = nil
        }
    }

    private func finishPendingCloudRekey() async {
        guard !isSaving, let pending = pendingCloudRekey, !pending.publicationStarted else { return }
        if !pending.ticket.isCompleted {
            let current = DatabaseListStore.databases.first { $0.id == pending.original.id }
            let originalCloud = pending.original.cloudSyncMetadata
            let observed = current?.cloudSyncMetadata
            let sameTarget = observed?.provider == originalCloud?.provider
                && observed?.accountId == originalCloud?.accountId && observed?.fileId == originalCloud?.fileId
            let unchangedEpoch = observed?.keyEpoch == originalCloud?.keyEpoch
                && observed?.localHeadOperationID == originalCloud?.localHeadOperationID
                && current?.lastMasterKeyChangeAt == pending.original.lastMasterKeyChangeAt
                && current?.keyFileBookmarkData == pending.original.keyFileBookmarkData
                && current?.keyFileFilename == pending.original.keyFileFilename
            let installedEpoch = observed?.keyEpoch == pending.change.epoch
                && observed?.localHeadOperationID == pending.ticket.operationID
                && current?.keyFileBookmarkData == pending.change.keyFileBookmarkData
                && current?.keyFileFilename == pending.change.keyFileFilename
            let sameReference = current?.bookmarkData == pending.original.bookmarkData
                && current?.hardwareKey == pending.original.hardwareKey
                && current?.legacyKeychainFilename == pending.original.legacyKeychainFilename
                && current?.isReadOnly == pending.original.isReadOnly
            if current == nil || !sameTarget || !sameReference || !(unchangedEpoch || installedEpoch) {
                revokePendingCloudRekey()
            }
            return
        }
        guard let sha = pending.ticket.payloadSHA, pending.cycle == lockCycleID,
              keyCommitPublicationActionID == pending.actionID, openTimeSHA512 == pending.baselineSHA,
              databaseReference.id == pending.original.id,
              databaseReference.cloudSyncMetadata?.keyEpoch == pending.original.cloudSyncMetadata?.keyEpoch,
              case .unlocked = sessionState else { revokePendingCloudRekey(); return }
        pendingCloudRekey?.publicationStarted = true
        defer {
            if pendingCloudRekey?.ticket === pending.ticket {
                pendingCloudRekey = nil
                if keyCommitPublicationActionID == pending.actionID { keyCommitPublicationActionID = nil }
            }
        }
        let original = pending.original
        let current = DatabaseListStore.databases.first { $0.id == original.id }
        guard let current, let cloud = current.cloudSyncMetadata, let old = original.cloudSyncMetadata,
              cloud.provider == old.provider, cloud.accountId == old.accountId, cloud.fileId == old.fileId,
              cloud.keyEpoch == pending.change.epoch, cloud.localHeadOperationID == pending.ticket.operationID,
              current.bookmarkData == original.bookmarkData, current.hardwareKey == original.hardwareKey,
              current.legacyKeychainFilename == original.legacyKeychainFilename, current.isReadOnly == original.isReadOnly,
              current.keyFileBookmarkData == pending.change.keyFileBookmarkData,
              current.keyFileFilename == pending.change.keyFileFilename else { return }
        let saveExpress = expressUnlockKeySaveOperation
        let storeKey = storedKeyStoreOperation
        let deleteKey = storedKeyDeleteOperation
        do {
            _ = try await publishCloudKeyEffect(reference: current, sha512: sha, actionID: pending.actionID) {
                saveExpress(nil, current)
                return Self.refreshStoredCompositeKeyItemsAfterRekey(pending.key, reference: current,
                    hasStoredKey: { _ in pending.hadStoredKey }, storeKey: storeKey, deleteKey: deleteKey)
            }
            guard pending.cycle == lockCycleID, keyCommitPublicationActionID == pending.actionID,
                  pendingCloudRekey?.ticket === pending.ticket, pendingCloudRekey?.publicationStarted == true,
                  case .unlocked = sessionState else { return }
            compositeKey = pending.key
            sessionKeyFileData = pending.keyFileData
            openTimeSHA512 = sha
            databaseReference = current
            quickUnlockItemHoldsSessionKey = false
        } catch { localPublicationFailure("cloud-rekey-recovery-publication", error) }
    }

    private func publishCloudKeyEffect<T: Sendable>(
        reference: DatabaseReference, sha512: Data, actionID: UUID,
        cleanup: @escaping @Sendable (T) -> Void = { _ in }, _ effect: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard keyCommitPublicationActionID == actionID else { throw CloudSaveRecoveryWarning() }
        let permit = DatabaseListStore.KeyCommitPublicationPermit(actionID: actionID, lockCycleID: lockCycleID)
        keyCommitPublicationPermit?.close()
        keyCommitPublicationPermit = permit
        defer { if keyCommitPublicationPermit === permit { keyCommitPublicationPermit = nil } }
        let io = keyCommitPublicationIO
        let result = try await CoordinatedFileReader.performBlocking(timeout: keyCommitPublicationTimeout,
            onInterruption: { permit.close() }) {
            defer { io.didFinish(); permit.finishWorker() }
            let result = try DatabaseListStore.withCloudKeyPublication(for: reference, sha512: sha512,
                permit: permit, io: io, effect)
            cleanup(result)
            return result
        }
        guard keyCommitPublicationActionID == actionID else { throw CloudSaveRecoveryWarning() }
        return result
    }

    nonisolated private static func refreshStoredCompositeKeyItemsAfterRekey(
        _ newCompositeKey: SymmetricKey, reference: DatabaseReference,
        hasStoredKey: StoredKeyPresenceCheck, storeKey: StoredKeyStoreOperation, deleteKey: StoredKeyDeleteOperation
    ) -> (stored: Bool, hadStoredKey: Bool) {
        guard hasStoredKey(reference) else { return (false, false) }

        do {
            try storeKey(newCompositeKey, reference)
            QuickUnlockKeychain.recordMasterKeyEntry(for: reference.id)

            if let legacyFilename = reference.legacyKeychainFilename {
                KeychainService.deleteLegacyCompositeKey(forFilename: legacyFilename)
            }
            return (true, true)
        } catch {
            // A stale stored key would break biometric unlock outright; drop it
            // so unlock falls back to the new password. The legacy entry must
            // go too — `QuickUnlockKeychain.retrieveStoredKey` falls back to
            // it otherwise.
            deleteKey(reference)
            if let legacyFilename = reference.legacyKeychainFilename {
                KeychainService.deleteLegacyCompositeKey(forFilename: legacyFilename)
            }
            return (false, true)
        }
    }

    /// For a save under the session's own composite key. Without a
    /// quick-unlock item holding that key the saved version's key would open
    /// what quick unlock cannot, so the stale item is only dropped.
    private func replaceExpressUnlockKeyAfterSave(with key: ExpressUnlockKey?, sha512: Data) {
        expressUnlockKeySaveOperation(quickUnlockItemHoldsSessionKey ? key : nil, databaseReference)
    }

    private struct CloudSaveAuthority {
        let reference: DatabaseReference
        let actionID: UUID
        let cycle: Int
        let ticket: CloudDatabaseSaver.SaveTicket
    }

    private func publishCloudExpressKeyAfterSave(_ key: ExpressUnlockKey?, sha512: Data, actionID: UUID,
                                                authority: CloudSaveAuthority?) async throws {
        guard let authority, authority.actionID == actionID, authority.cycle == lockCycleID,
              keyCommitPublicationActionID == actionID, authority.ticket.payloadSHA == sha512 else { return }
        var capturedReference = authority.reference
        capturedReference.updateCloudSyncMetadata { $0.localHeadOperationID = authority.ticket.operationID }
        let reference = capturedReference
        let effect = expressUnlockKeySaveOperation
        let desired = quickUnlockItemHoldsSessionKey ? key : nil
        do {
            let hasQueuedDelivery = try await CoordinatedFileReader.performBlocking(timeout: keyCommitPublicationTimeout) {
                try PendingUploadQueue.readJournal(for: reference.id).isEmpty == false
            }
            // The journal owns queued ciphertext; optional express-key refresh waits for delivery.
            guard !hasQueuedDelivery, authority.cycle == lockCycleID,
                  keyCommitPublicationActionID == actionID else { return }
            try await publishCloudKeyEffect(reference: reference, sha512: sha512, actionID: actionID) {
                effect(desired, reference)
            }
        } catch {
            localPublicationFailure("cloud-save-key-publication", error)
            throw CloudSaveRecoveryWarning()
        }
    }

    @discardableResult
    private func persistKeyFileAssociation(bookmarkData: Data?, filename: String?, changedAt suppliedDate: Date? = nil) -> DatabaseListStore.KeyFilePreferenceOutcome {
        let changedAt = suppliedDate ?? nowProvider()
        let outcome = DatabaseListStore.setKeyFileAssociation(
            for: databaseReference, bookmarkData: bookmarkData, filename: filename,
            masterKeyChangedAt: changedAt
        )
        // The installed file needs these factors even if the list write failed.
        databaseReference.keyFileBookmarkData = bookmarkData
        databaseReference.keyFileFilename = filename
        databaseReference.lastMasterKeyChangeAt = changedAt
        return outcome
    }

    /// Re-encrypts the unlocked database with a different cipher, key
    /// derivation, or compression setting under the same master key. A nil
    /// argument keeps the file's current value.
    ///
    /// A conflict with concurrent changes aborts cleanly
    /// (`EncryptionSettingsError.conflict`) with the file and the session
    /// untouched.
    func changeEncryptionSettings(
        cipher: DatabaseCreationCipher?,
        keyDerivation: EncryptionSettingsKeyDerivation?,
        isCompressed: Bool?
    ) async throws {
        revokePendingCloudRekey()
        guard case .unlocked = sessionState, let compositeKey, let openTimeSHA512 else {
            throw EncryptionSettingsError.sessionUnavailable
        }
        guard isReadOnly == false else {
            throw EncryptionSettingsError.databaseIsReadOnly
        }
        guard isSaving == false else {
            throw EncryptionSettingsError.saveInProgress
        }
        guard draft == nil || draft?.isDirty == false else {
            throw EncryptionSettingsError.unsavedChanges
        }
        // Pending upload markers hold bytes written under the old settings;
        // draining them afterwards would silently revert the remote.
        if databaseReference.isCloudBacked, pendingUploadMarkerCheck(databaseReference) {
            throw EncryptionSettingsError.pendingUploadsExist
        }
        guard cipher != nil || keyDerivation != nil || isCompressed != nil else { return }

        let change = EncryptionSettingsChange(
            cipherID: cipher?.outerCipher.uuid,
            kdfParameters: try keyDerivation?.kdfParameters(),
            compressionFlags: isCompressed.map { $0 ? 1 : 0 }
        )
        let workingDraft = try makeWorkingDraft()

        let expectedLockCycleID = lockCycleID

        let cloudKeyAction = databaseReference.isCloudBacked ? UUID() : nil
        if let cloudKeyAction {
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = cloudKeyAction
        }
        defer {
            if let cloudKeyAction, keyCommitPublicationActionID == cloudKeyAction { keyCommitPublicationActionID = nil }
        }
        isSaving = true
        saveError = nil
        var succeeded = false
        defer {
            if !succeeded { failedSettingsWriteCount += 1 }
            isSaving = false
        }

        try await refreshSameEpochKeyFilePreference()
        let authority = cloudKeyAction.map { CloudSaveAuthority(reference: databaseReference, actionID: $0,
            cycle: expectedLockCycleID, ticket: CloudDatabaseSaver.SaveTicket()) }
        let saveResult: SaveResult
        switch databaseReference.source {
        case .local:
            saveResult = try await localSaveOperation(
                workingDraft,
                databaseReference,
                compositeKey,
                openTimeSHA512,
                nil,
                nil,
                change
            )
        case .cloud:
            saveResult = try await CloudDatabaseSaver.$saveTicket.withValue(authority?.ticket) { try await cloudSaveOperation(
                workingDraft,
                databaseReference,
                compositeKey,
                openTimeSHA512,
                nil,
                databaseReference.expectedCloudRevision,
                nil,
                change
            ) }
        }

        switch saveResult {
        case .saved(let newSHA512, _, let localCommit), .committedWithoutConfirmedDurability(let newSHA512, _, let localCommit, _):
            // The reference carries the new cloud revision, so it updates even
            // if the session locked mid-flight. The new KDF settings have no
            // express key until the next unlock or save stores one.
            if let cloudKeyAction {
                if expectedLockCycleID == lockCycleID, keyCommitPublicationActionID == cloudKeyAction { self.openTimeSHA512 = newSHA512 }
                try await publishCloudExpressKeyAfterSave(nil, sha512: newSHA512, actionID: cloudKeyAction, authority: authority)
            } else { expressUnlockKeySaveOperation(nil, databaseReference) }
            refreshDatabaseReference()
            if expectedLockCycleID == lockCycleID {
                rememberCommittedCiphertext(localCommit)
                self.openTimeSHA512 = newSHA512
                // Same as `changeMasterKey`: edits that landed behind this
                // save no-oped on `isSaving`, so flush them once it resets.
                if saveResult.hasUnconfirmedDurability == false, draft?.isDirty == true {
                    Task { await self.saveHandlingError() }
                }
            }
            if saveResult.hasUnconfirmedDurability { if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                    throw SaveDurabilityWarning(scope: saveResult.warningScope) }
            succeeded = true
        case .indeterminate(let scope):
            if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                throw SaveUnknownOutcomeWarning(scope: scope)
        case .conflict:
            throw EncryptionSettingsError.conflict
        }
    }

    private func rememberCommittedCiphertext(_ receipt: PendingLocalSaveStore.CommitReceipt?) {
        guard !databaseReference.isCloudBacked, let data = receipt?.encryptedSnapshot else { return }
        authenticatedLocalCiphertext = data
        pendingBookmarkRead = nil
    }

    var canExportLocalRecoveryDraft: Bool {
        !databaseReference.isCloudBacked && sessionState == .unlocked && !isReadOnly && isDirty && compositeKey != nil && !isSaving
    }

    private func localConflictRequiresRecovery() async -> Bool {
        guard !databaseReference.isCloudBacked else { return false }
        let reference = databaseReference
        return await Task.detached { PendingLocalSaveStore.requiresConflictRecovery(for: reference) }.value
    }

    func refreshLocalConflictRecovery() async {
        // A save acting on the conflict holds its own admission until it settles; that is not pending recovery.
        guard let observed = saveConflict, !databaseReference.isCloudBacked, !isSaving else { return }
        let cycle = lockCycleID
        let required = await localConflictRequiresRecovery()
        guard cycle == lockCycleID, saveConflict == observed, !isSaving else { return }
        var current = observed
        current.requiresLocalRecovery = required
        saveConflict = current
    }

    private func guardLocalConflictAction() async throws {
        let cycle = lockCycleID
        let recovery = await localConflictRequiresRecovery()
        guard cycle == lockCycleID else { throw CancellationError() }
        if recovery {
            pendingUploadMergeFailure = .localSourceRecovery
            throw PendingLocalSaveStore.OwnershipError.recoveryRequired
        }
    }

    nonisolated static func verifyRecoveryExport(_ bytes: Data, draft: DatabaseDraft, compositeKey: SymmetricKey) throws {
        guard let expectedPool = draft.binaryPoolFields else { throw SaveError.saveContextUnavailable }
        let opened = try KDBXParser.parse(data: bytes, compositeKey: compositeKey,
            sessionKey: draft.writerSessionKey, kdfPolicy: .mainApp)
        let expected = try KDBXWriter.document(rootGroup: draft.rootGroup, meta: draft.meta, sessionKey: draft.writerSessionKey)
        let actual = try KDBXWriter.document(rootGroup: opened.rootGroup, meta: opened.meta, sessionKey: draft.writerSessionKey)
        // Compare the representable XML, including the writer's timestamp precision.
        let comparisonKey = try SecureRandom.data(count: 64)
        let expectedXML = try expected.serialized(innerStream: .chaCha20, innerStreamKey: comparisonKey)
        let actualXML = try actual.serialized(innerStream: .chaCha20, innerStreamKey: comparisonKey)
        guard expectedXML == actualXML, expectedPool == opened.header.innerHeaderBinaryFields else {
            throw SaveError.reencryptionVerificationFailed
        }
    }

    func makeLocalRecoveryExport() async throws -> DatabaseExportService.ExportPayload {
        guard !isReadOnly else { throw SaveError.databaseIsReadOnly }
        guard !databaseReference.isCloudBacked, case .unlocked = sessionState,
              let draft, draft.isDirty, let compositeKey, !isSaving else { throw SaveError.saveContextUnavailable }
        let cycle = lockCycleID
        let revision = contentRevision
        let reference = databaseReference
        let encrypt = conflictCopyEncryptionOperation
        func export(using source: Data) async throws -> DatabaseExportService.ExportPayload {
            guard !Task.isCancelled, cycle == lockCycleID, revision == contentRevision, case .unlocked = sessionState else { throw SaveError.saveContextUnavailable }
            let bytes = try await encrypt(draft, compositeKey, source)
            try await Task.detached {
                try Self.verifyRecoveryExport(bytes, draft: draft, compositeKey: compositeKey)
            }.value
            guard !Task.isCancelled, cycle == lockCycleID, revision == contentRevision, case .unlocked = sessionState else { throw SaveError.saveContextUnavailable }
            let copyName = DatabaseExportService.currentCopyFilename(for: reference, date: conflictCopyDateProvider(), timeZone: .current)
            let stem = (copyName as NSString).deletingPathExtension
            return .init(data: bytes, suggestedFilename: "\(stem) - \(String(localized: "Unsaved Changes")).kdbx")
        }
        // These are bounded ciphertext references, never serialized session secrets.
        for source in [authenticatedLocalCiphertext].compactMap({ $0 }) {
            if let exported = try? await export(using: source) { return exported }
            guard !Task.isCancelled, cycle == lockCycleID, revision == contentRevision, case .unlocked = sessionState else { throw SaveError.saveContextUnavailable }
        }
        var candidates: [Data] = []
        if let snapshot = try? await Task.detached(operation: { try PendingLocalSaveStore.recovery(for: reference.id) }).value,
           let evidence = snapshot.keyEvidence,
           let saved = try? await LocalDatabaseSaver.exportKeyEpochCopy(evidence, for: reference) { candidates.append(saved) }
        if let current = try? await DatabaseExportService.exportCurrentCopy(for: reference) { candidates.append(current.data) }
        for backup in DatabaseExportService.backups(for: reference) {
            if let payload = try? await DatabaseExportService.exportBackup(backup, for: reference) { candidates.append(payload.data) }
        }
        for source in candidates {
            if let exported = try? await export(using: source) { return exported }
            guard !Task.isCancelled, cycle == lockCycleID, revision == contentRevision, case .unlocked = sessionState else { throw SaveError.saveContextUnavailable }
        }
        throw SaveError.saveContextUnavailable
    }

    func saveAsConflictCopy() async throws {
        guard let draft, let saveConflict, let compositeKey else {
            throw SaveError.saveContextUnavailable
        }

        let copyCycle = lockCycleID
        let copyRevision = contentRevision
        let copyReference = databaseReference
        let bytes = try await conflictCopyEncryptionOperation(
            draft,
            compositeKey,
            saveConflict.remoteData
        )
        guard !Task.isCancelled, copyCycle == lockCycleID, copyRevision == contentRevision,
              databaseReference == copyReference, case .unlocked = sessionState else { throw SaveError.saveContextUnavailable }
        let filename = conflictCopyFilename(for: copyReference.filename)

        switch copyReference.source {
        case .local:
            try await localConflictCopyOperation(copyReference, filename, bytes)
        case .cloud(let metadata):
            let batchID = UUID()
            for attempt in 1...Self.conflictCopyNameAttemptLimit {
                let stillCurrent = try await Task.detached {
                    try DatabaseListStore.readDatabasesStrict().contains { Self.matchesConflictCopyAuthority(copyReference, $0) }
                }.value
                guard stillCurrent, !Task.isCancelled, copyCycle == lockCycleID, copyRevision == contentRevision,
                      databaseReference == copyReference, case .unlocked = sessionState else { throw SaveError.saveContextUnavailable }
                let candidate = attempt == 1 ? filename : Self.uniquifiedConflictCopyName(filename, attempt: attempt)
                let fileID = copyReference.cloudProviderKind == .googleDrive
                    ? candidate : Self.siblingCloudConflictFileID(currentFileID: metadata.fileId, filename: candidate)
                do {
                    try await cloudConflictCopyOperation(copyReference, fileID, bytes, batchID)
                    break
                } catch let error as CloudProviderError {
                    guard case .conflict = error, attempt < Self.conflictCopyNameAttemptLimit else { throw error }
                }
            }
        }

        guard !Task.isCancelled, copyCycle == lockCycleID, copyRevision == contentRevision,
              databaseReference == copyReference, case .unlocked = sessionState else { throw SaveError.saveContextUnavailable }
        discardDraft()
    }

    nonisolated static func matchesConflictCopyAuthority(_ captured: DatabaseReference, _ current: DatabaseReference) -> Bool {
        guard let original = captured.cloudSyncMetadata, let latest = current.cloudSyncMetadata else { return false }
        return captured.id == current.id && original.provider == latest.provider && original.accountId == latest.accountId
            && original.fileId == latest.fileId && original.localHeadOperationID == latest.localHeadOperationID
            && original.keyEpoch == latest.keyEpoch && captured.lastMasterKeyChangeAt == current.lastMasterKeyChangeAt
            && PendingLocalSaveStore.PreferenceObservation(captured).matches(current)
            && captured.hardwareKey == current.hardwareKey && captured.legacyKeychainFilename == current.legacyKeychainFilename
            && captured.isReadOnly == current.isReadOnly && captured.filename == current.filename
    }

    /// Reconciles the file that caused the conflict into the current draft and
    /// saves the combined result, record by record (`KDBXMerger`).
    ///
    /// The write is gated on the bytes the conflict reported, not the
    /// session's open-time state: those are the bytes this merge read and
    /// folded in, so they are what it may replace. If the file moved again
    /// since the conflict was captured the gate trips and the conflict
    /// re-surfaces with the fresher content — one attempt per invocation, so
    /// the loop only ever advances when the user asks it to.
    ///
    /// Nothing here is destructive on failure: the draft, the conflict, and
    /// the fallback options all survive every early return.
    func mergeAndSave() async throws {
        revokePendingCloudRekey()
        try await guardLocalConflictAction()
        if isReadOnly {
            throw SaveError.databaseIsReadOnly
        }

        guard case .unlocked = sessionState,
              isSaving == false,
              let conflict = saveConflict,
              let compositeKey,
              let sessionKey,
              let openTimeSHA512
        else {
            mergeFailure = .sessionUnavailable
            return
        }

        // The draft's tree is the local side, so unsaved edits take part in the
        // merge rather than being written over it.
        let localDraft = try makeWorkingDraft()
        // The pool the merged draft writes, files the unsaved edits added
        // included; the merger checks the remote's refs against it.
        let localBinaryPoolFields = localDraft.binaryPoolFields
        let expectedLockCycleID = lockCycleID

        let cloudKeyAction = databaseReference.isCloudBacked ? UUID() : nil
        if let cloudKeyAction {
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = cloudKeyAction
        }
        defer {
            if let cloudKeyAction, keyCommitPublicationActionID == cloudKeyAction { keyCommitPublicationActionID = nil }
        }
        isSaving = true
        saveError = nil
        mergeFailure = nil
        mergeSummaryMessage = nil
        defer {
            isSaving = false
        }

        let mergedCloudSources: [PendingUploadQueue.StoredMarker]
        if databaseReference.isCloudBacked {
            let id = databaseReference.id
            mergedCloudSources = try await Task.detached { try PendingUploadQueue.readJournal(for: id) }.value
            guard CloudJournalDecision.admission(of: .merge, beside: mergedCloudSources) == .admitted else { throw CloudSaveRecoveryWarning() }
        } else { mergedCloudSources = [] }

        let merged: KDBXMerger.Merged
        var mergeContext: CloudDatabaseSaver.MergeContext?
        do {
            if !mergedCloudSources.isEmpty {
                let reference = databaseReference
                let remote = try await cloudRefreshOperation(reference) { _ in }
                let authenticated = try await CloudMergeAuthentication.merging(reference: reference, sources: mergedCloudSources,
                    remote: remote, draft: localDraft, compositeKey: compositeKey, sessionKey: sessionKey)
                merged = authenticated.0
                mergeContext = try await Task.detached { try CloudDatabaseSaver.MergeContext.capture(authenticated.1) }.value
            } else {
                merged = try await Self.mergeRemoteOffMain(remoteData: conflict.remoteData, compositeKey: compositeKey,
                    sessionKey: sessionKey, localRootGroup: localDraft.rootGroup, localMeta: localDraft.meta,
                    localBinaryPoolFields: localBinaryPoolFields ?? [])
            }
        } catch let source as CloudMergeAuthentication.SourceFailure {
            mergeFailure = source.failure
            return
        } catch let failure as DatabaseMergeFailure {
            mergeFailure = failure
            return
        }
        if let mergeContext {
            activeCloudMergeContext?.revoke()
            activeCloudMergeContext = mergeContext
        }
        defer { mergeContext?.finish(); if activeCloudMergeContext === mergeContext { activeCloudMergeContext = nil } }

        // Locked while the merge ran: the merged tree holds session secrets and
        // must not resurrect behind the lock screen.
        guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { mergeContext?.revoke(); return }

        let mergedDraft = DatabaseDraft(
            rootGroup: merged.rootGroup,
            meta: merged.meta,
            sessionKey: sessionKey,
            binaryPoolFields: localBinaryPoolFields
        )

        // A merge that adds nothing still has to write: the remote holding no
        // new records says nothing about the user's unsaved edits, which are
        // the reason this save was attempted at all. Only the confirmation
        // wording changes.
        let authority = cloudKeyAction.map { CloudSaveAuthority(reference: databaseReference, actionID: $0,
            cycle: expectedLockCycleID, ticket: CloudDatabaseSaver.SaveTicket(operationID: mergeContext?.operationID ?? UUID())) }
        let saveResult: SaveResult
        switch databaseReference.source {
        case .local:
            saveResult = try await localSaveOperation(
                mergedDraft,
                databaseReference,
                compositeKey,
                openTimeSHA512,
                conflict.remoteSHA512,
                nil,
                nil
            )
        case .cloud:
            let context = mergeContext
            saveResult = try await withTaskCancellationHandler {
                try await CloudDatabaseSaver.$mergeContext.withValue(context) { try await CloudDatabaseSaver.$saveTicket.withValue(authority?.ticket) { try await cloudSaveOperation(
                mergedDraft,
                databaseReference,
                compositeKey,
                openTimeSHA512,
                context?.remoteSHA512 ?? conflict.remoteSHA512,
                databaseReference.expectedCloudRevision,
                nil,
                nil
            ) } }
            } onCancel: { context?.revoke() }
        }

        guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }

        switch saveResult {
        case .saved(let newSHA512, let expressKey, let localCommit),
                 .committedWithoutConfirmedDurability(let newSHA512, let expressKey, let localCommit, _):
            if !databaseReference.isCloudBacked { replaceExpressUnlockKeyAfterSave(with: expressKey, sha512: newSHA512) }
            rememberCommittedCiphertext(localCommit)
            rootGroup = mergedDraft.rootGroup
            unlockedMeta = mergedDraft.meta
            binaryPool = localBinaryPoolFields.map(BinaryPool.init(rawFields:)) ?? binaryPool
            self.openTimeSHA512 = newSHA512
            saveConflict = nil
            saveError = nil
            draft = draftReplayingEditsArriving(after: localDraft, onto: mergedDraft)
            if let cloudKeyAction {
                try await publishCloudExpressKeyAfterSave(expressKey, sha512: newSHA512, actionID: cloudKeyAction, authority: authority)
                guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }
            }
            if let mergeContext, !saveResult.hasUnconfirmedDurability {
                let failure = localPublicationFailure
                try await Task.detached { try mergeContext.consume(sha512: newSHA512, onFailure: failure) }.value
            }
            refreshDatabaseReference()
            populateCredentialStoreIfNeeded(root: mergedDraft.rootGroup, skippingUnchangedPublication: true)
            refreshPendingUploadConflict()
            if saveResult.hasUnconfirmedDurability { if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                    throw SaveDurabilityWarning(scope: saveResult.warningScope) }
            mergeSummaryMessage = Self.mergeSummaryMessage(for: merged.summary)
        case .indeterminate(let scope):
            if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                throw SaveUnknownOutcomeWarning(scope: scope)
        case .conflict(let remoteSHA512, let remoteData):
            // Strictly different bytes from the conflict just merged — the gate
            // accepted those — so this is a value change the alert observes.
            let requiresRecovery = await localConflictRequiresRecovery()
            guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }
            saveConflict = SaveConflict(remoteSHA512: remoteSHA512, remoteData: remoteData,
                requiresLocalRecovery: requiresRecovery)
        }
    }

    func dismissMergeFailure() {
        mergeFailure = nil
    }

    /// Transfers authenticated pending snapshots into one durable queued output;
    /// provider delivery remains a separate journal operation.
    func mergePendingUploads() async throws {
        revokePendingCloudRekey()
        guard case .unlocked = sessionState,
              databaseReference.isCloudBacked,
              isReadOnly == false,
              isSaving == false,
              saveConflict == nil,
              let compositeKey,
              let sessionKey,
              let openTimeSHA512
        else {
            pendingUploadMergeFailure = .sessionUnavailable
            return
        }

        let reference = databaseReference
        let recovery = pendingUploadRecovery
        let expectedLockCycleID = lockCycleID

        let cloudKeyAction = databaseReference.isCloudBacked ? UUID() : nil
        if let cloudKeyAction {
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = cloudKeyAction
        }
        defer {
            if let cloudKeyAction, keyCommitPublicationActionID == cloudKeyAction { keyCommitPublicationActionID = nil }
        }
        isSaving = true
        saveError = nil
        pendingUploadMergeFailure = nil
        mergeSummaryMessage = nil
        defer {
            isSaving = false
        }

        let lookup = await Task.detached(priority: .userInitiated) {
            PendingUploadRecovery.lookUpPayloads(for: reference, environment: recovery)
        }.value
        guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }

        let payloads: [PendingUploadRecovery.Payload]
        switch lookup {
        case .noConflicts:
            hasPendingUploadConflict = false
            return
        case .unavailable:
            pendingUploadMergeFailure = .changeUnavailable
            return
        case .unidentified:
            pendingUploadMergeFailure = .changeUnidentified
            return
        case .recovered(let recovered):
            payloads = recovered
        }

        // Unsaved edits take part, as in `mergeAndSave`: the upload below
        // writes the whole tree, so leaving them out would drop them.
        let localDraft = try makeWorkingDraft()
        let localBinaryPoolFields = localDraft.binaryPoolFields
        let sources = try await Task.detached { try PendingUploadQueue.readJournal(for: reference.id) }.value
        let remoteResolution = try await cloudRefreshOperation(reference) { _ in }
        guard expectedLockCycleID == lockCycleID, keyCommitPublicationActionID == cloudKeyAction else { return }
        let merged: KDBXMerger.Merged
        let authentication: CloudMergeAuthentication
        do {
            (merged, authentication) = try await CloudMergeAuthentication.merging(reference: reference, sources: sources,
                remote: remoteResolution, draft: localDraft, compositeKey: compositeKey, sessionKey: sessionKey,
                locations: Dictionary(uniqueKeysWithValues: payloads.map { ($0.storedMarker.id, $0.location) }))
        } catch let source as CloudMergeAuthentication.SourceFailure {
            switch source.failure {
            case .remoteUnreadable: pendingUploadMergeFailure = .changeUnreadable(source.location)
            case .attachmentsDiverged: pendingUploadMergeFailure = .attachmentsDiverged(source.location)
            case .sessionUnavailable: pendingUploadMergeFailure = .sessionUnavailable
            }
            return
        }
        let context = try await Task.detached { try CloudDatabaseSaver.MergeContext.capture(authentication) }.value
        guard expectedLockCycleID == lockCycleID, keyCommitPublicationActionID == cloudKeyAction else { context.revoke(); return }
        activeCloudMergeContext?.revoke()
        activeCloudMergeContext = context
        defer { context.finish(); if activeCloudMergeContext === context { activeCloudMergeContext = nil } }
        let mergedDraft = DatabaseDraft(rootGroup: merged.rootGroup, meta: merged.meta, sessionKey: sessionKey,
            binaryPoolFields: localBinaryPoolFields)
        // Even an unchanged tree needs an installed durable output before source ownership transfers.
        let authority = cloudKeyAction.map { CloudSaveAuthority(reference: reference, actionID: $0,
            cycle: expectedLockCycleID, ticket: CloudDatabaseSaver.SaveTicket(operationID: context.operationID)) }
        let saveResult = try await withTaskCancellationHandler {
            try await CloudDatabaseSaver.$mergeContext.withValue(context) { try await CloudDatabaseSaver.$saveTicket.withValue(authority?.ticket) { try await cloudSaveOperation(
            mergedDraft,
            reference,
            compositeKey,
            openTimeSHA512,
            authentication.remoteSHA512,
            reference.expectedCloudRevision,
            nil,
            nil
        ) } }
        } onCancel: { context.revoke() }

        switch saveResult {
        case .saved(let newSHA512, let expressKey, _),
             .committedWithoutConfirmedDurability(let newSHA512, let expressKey, _, _):
            let failure = localPublicationFailure
            let transferred = await Task.detached(priority: .userInitiated) {
                do {
                    guard !saveResult.hasUnconfirmedDurability else { return false }
                    try context.consume(sha512: newSHA512, onFailure: failure)
                    return true
                } catch { failure("cloud-merge-handoff", error); return false }
            }.value
            guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }

            if !databaseReference.isCloudBacked { replaceExpressUnlockKeyAfterSave(with: expressKey, sha512: newSHA512) }
            rootGroup = mergedDraft.rootGroup
            unlockedMeta = mergedDraft.meta
            binaryPool = localBinaryPoolFields.map(BinaryPool.init(rawFields:)) ?? binaryPool
            self.openTimeSHA512 = newSHA512
            draft = draftReplayingEditsArriving(after: localDraft, onto: mergedDraft)
            if let cloudKeyAction {
                try await publishCloudExpressKeyAfterSave(expressKey, sha512: newSHA512, actionID: cloudKeyAction, authority: authority)
                guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }
            }
            refreshDatabaseReference()
            populateCredentialStoreIfNeeded(root: mergedDraft.rootGroup, skippingUnchangedPublication: true)
            refreshPendingUploadConflict()
            if saveResult.hasUnconfirmedDurability { if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                    throw SaveDurabilityWarning(scope: saveResult.warningScope) }
            if !transferred { throw SaveBookkeepingWarning() }
            mergeSummaryMessage = String(localized: "The change saved through AutoFill was merged into the cached copy and queued for upload.")
        case .indeterminate(let scope):
            if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                throw SaveUnknownOutcomeWarning(scope: scope)
        case .conflict:
            guard expectedLockCycleID == lockCycleID,
                  cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction else { return }
            pendingUploadMergeFailure = .cloudChanged
        }
    }

    func dismissPendingUploadMergeFailure() {
        pendingUploadMergeFailure = nil
    }

    @discardableResult
    func mergePendingLocalSaves() async -> PendingLocalSaveMergeResult {
        guard case .unlocked = sessionState,
              databaseReference.isCloudBacked == false,
              isReadOnly == false,
              isSaving == false,
              saveConflict == nil,
              draft?.isDirty != true,
              let compositeKey,
              let sessionKey,
              let openTimeSHA512
        else {
            return .settledOrDeferred
        }

        await adoptListBookmarkRenewalOfSameFile()
        guard case .unlocked = sessionState, isSaving == false else { return .settledOrDeferred }
        let reference: DatabaseReference
        var completedMergeReference: DatabaseReference?
        let expectedLockCycleID = lockCycleID
        let pendingSaves: [PendingLocalSaveStore.PendingSave]
        do {
            let (observed, loaded) = try await readFollowingListBookmarkRenewals { reference in
                try DatabaseListStore.withLocalCacheReference(reference, allowNewReference: false) {
                    let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
                    return (recovery, recovery.needsRecovery ? [] : PendingLocalSaveStore.saves(for: reference.id))
                }
            }
            reference = observed
            guard expectedLockCycleID == lockCycleID, databaseReference == reference,
                  self.compositeKey == compositeKey, self.sessionKey == sessionKey, self.openTimeSHA512 == openTimeSHA512,
                  !isSaving, draft?.isDirty != true, saveConflict == nil else { return .settledOrDeferred }
            if loaded.0.needsRecovery {
                pendingUploadMergeFailure = .localSourceRecovery
                return .settledOrDeferred
            }
            pendingSaves = loaded.1
        } catch {
            localPublicationFailure("merge-owner-load", error)
            if expectedLockCycleID == lockCycleID { pendingUploadMergeFailure = .localSourceRecovery }
            return .settledOrDeferred
        }
        guard pendingSaves.isEmpty == false,
              let localDraft = try? makeWorkingDraft() else {
            return .settledOrDeferred
        }
        let localBinaryPoolFields = localDraft.binaryPoolFields

        isSaving = true
        defer {
            isSaving = false
        }

        var mergedRootGroup = localDraft.rootGroup
        var mergedMeta = localDraft.meta
        var mergedReceipts: [PendingLocalSaveStore.Receipt] = []
        var unmergeableSaves: [(save: PendingLocalSaveStore.PendingSave, failure: DatabaseMergeFailure)] = []
        for pendingSave in pendingSaves {
            guard let source = try? await Task.detached(priority: .userInitiated, operation: {
                try PendingLocalSaveStore.read(pendingSave)
            }).value else {
                continue
            }
            do {
                let merged = try await Self.mergeRemoteOffMain(
                    remoteData: source.data,
                    compositeKey: compositeKey,
                    sessionKey: sessionKey,
                    localRootGroup: mergedRootGroup,
                    localMeta: mergedMeta,
                    localBinaryPoolFields: localBinaryPoolFields ?? []
                )
                mergedRootGroup = merged.rootGroup
                mergedMeta = merged.meta
                mergedReceipts.append(source.receipt)
            } catch let failure as DatabaseMergeFailure where failure != .sessionUnavailable {
                unmergeableSaves.append((pendingSave, failure))
            } catch {
                return .settledOrDeferred
            }
        }

        guard expectedLockCycleID == lockCycleID else { return .settledOrDeferred }

        if mergedReceipts.isEmpty == false {
            let mergedDraft = DatabaseDraft(
                rootGroup: mergedRootGroup,
                meta: mergedMeta,
                sessionKey: sessionKey,
                binaryPoolFields: localBinaryPoolFields
            )
            let storageIO = pendingLocalStorageIO
            let receipts = mergedReceipts
            let token: PendingLocalSaveStore.Token
            var admissionPhase = "merge-target-capture"
            do {
                let target = try await Task.detached { try LocalDatabaseSaver.captureTarget(for: reference) }.value
                admissionPhase = "merge-admission"
                token = try await Task.detached {
                    try PendingLocalSaveStore.admit(receipts, for: reference.id, target: target,
                        baseline: openTimeSHA512, masterKeyChangedAt: reference.lastMasterKeyChangeAt, io: storageIO)
                }.value
            } catch {
                localPublicationFailure(admissionPhase, error)
                if expectedLockCycleID == lockCycleID { pendingUploadMergeFailure = .localSourceRecovery }
                return .settledOrDeferred
            }
            guard expectedLockCycleID == lockCycleID, !Task.isCancelled else { return .settledOrDeferred }
            let saveResult: SaveResult
            do {
                saveResult = try await PendingLocalSaveStore.$saveToken.withValue(token) {
                    try await localSaveOperation(mergedDraft, reference, compositeKey, openTimeSHA512, nil, nil, nil)
                }
            } catch is LocalSaveBeforeReplacementFailure {
                let release = await Task.detached {
                    PendingLocalSaveStore.releaseAfterProvenNoReplacement(token, io: storageIO)
                }.value
                if release != .resolved, expectedLockCycleID == lockCycleID { pendingUploadMergeFailure = .localSourceRecovery }
                return .settledOrDeferred
            } catch {
                if expectedLockCycleID == lockCycleID { pendingUploadMergeFailure = .localSaveUnknown }
                return .settledOrDeferred
            }
            let newSHA512: Data
            let expressKey: ExpressUnlockKey?
            let localCommit: PendingLocalSaveStore.CommitReceipt?
            switch saveResult {
            case .saved(let sha, let key, let commit), .committedWithoutConfirmedDurability(let sha, let key, let commit, _):
                newSHA512 = sha; expressKey = key; localCommit = commit
            case .indeterminate:
                if expectedLockCycleID == lockCycleID { pendingUploadMergeFailure = .localSaveUnknown }
                return .settledOrDeferred
            case .conflict:
                let release = await Task.detached {
                    PendingLocalSaveStore.releaseAfterProvenNoReplacement(token, io: storageIO)
                }.value
                if release != .resolved, expectedLockCycleID == lockCycleID { pendingUploadMergeFailure = .localSourceRecovery }
                return .fileChangedSinceOpen
            }
            let ownerResolution = localCommit?.mergeCompletion?.resolution ?? .retainedForRecovery
            guard expectedLockCycleID == lockCycleID else { return .settledOrDeferred }

            replaceExpressUnlockKeyAfterSave(with: expressKey, sha512: newSHA512)
            rememberCommittedCiphertext(localCommit)
            rootGroup = mergedDraft.rootGroup
            unlockedMeta = mergedDraft.meta
            binaryPool = localBinaryPoolFields.map(BinaryPool.init(rawFields:)) ?? binaryPool
            self.openTimeSHA512 = newSHA512
            draft = draftReplayingEditsArriving(after: localDraft, onto: mergedDraft)
            if let localCommit, localCommit.databaseID == reference.id,
               localCommit.operationID == token.admission.operationID, localCommit.sha512 == newSHA512,
               localCommit.targetDurabilityConfirmed, let renewal = localCommit.mergeCompletion?.bookmark,
               localCommit.installedTarget == renewal.target, renewal.after.id == reference.id,
               PendingLocalSaveStore.PreferenceObservation(reference).matches(renewal.before), databaseReference == reference {
                databaseReference.bookmarkData = renewal.after.bookmarkData
                completedMergeReference = databaseReference
            }
            populateCredentialStoreIfNeeded(root: mergedDraft.rootGroup, skippingUnchangedPublication: true)
            if saveResult.hasUnconfirmedDurability {
                pendingUploadMergeFailure = saveResult.warningScope == .recoveryRecord ? .localSaveBookkeeping : .localSaveDurability
                return .settledOrDeferred
            }
            if ownerResolution != .resolved {
                pendingUploadMergeFailure = .localSaveBookkeeping
                return .settledOrDeferred
            }
        }

        for unmergeable in unmergeableSaves {
            let backupURL: URL
            do { backupURL = try PendingLocalSaveStore.moveToBackups(unmergeable.save, for: reference) }
            catch { pendingUploadMergeFailure = .localSourceRecovery; continue }
            pendingUploadMergeFailure = unmergeable.failure == .attachmentsDiverged
                ? .attachmentsDivergedFromFile(backup: backupURL)
                : .changeUnreadable(.backup(backupURL))
        }

        // The unlock and the saver left the shared copy alone while saves were
        // pending. Bring it up to the file, unless another AutoFill save has
        // arrived in the meantime.
        let failure = localPublicationFailure
        let tailReference = completedMergeReference ?? reference
        await Task.detached(priority: .userInitiated) {
            guard PendingLocalSaveStore.hasSaves(for: tailReference.id) == false else { return }
            var stage = "lease"
            do {
                let lease = try PendingLocalSaveStore.captureCacheReadLease(for: tailReference)
                stage = "location"
                guard let url = DatabaseListStore.resolveDatabaseURL(for: tailReference, renewBookmark: false) else { throw SaveError.databaseLocationUnavailable }
                stage = "read"
                let data = try Self.readSecurityScopedData(from: url)
                let renewed = lease.bookmarkRenewal != nil
                try LocalDatabaseSaver.cacheLocalSnapshot(data, for: tailReference, lease: lease, onFailure: { phase, _ in
                    stage = "cache-" + phase.rawValue + (renewed ? "-renewed" : "-original")
                })
            } catch { failure("merge-tail-" + stage, error) }
        }.value
        return .settledOrDeferred
    }

    // MARK: - Merge from File

    /// Nothing unsaved, unresolved or in flight that a merge would have to take along.
    var isReadyForFileMerge: Bool {
        isSaving == false && isSyncingCloud == false && isDirty == false && hasUnsavedEditor == false
            && saveConflict == nil && hasPendingUploadConflict == false
    }

    /// Merges `data`, another copy of this database, in memory and returns the
    /// result for review. Without `key` the session's own composite key is
    /// tried. Nothing is staged or written.
    func prepareFileMerge(data: Data, key: FileMergeKey?) async throws -> FileMergeProposal {
        guard case .unlocked = sessionState, let compositeKey, let sessionKey, let openTimeSHA512 else {
            throw FileMergeFailure.sessionUnavailable
        }
        guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
        guard isReadyForFileMerge else { throw FileMergeFailure.unfinishedChanges }

        let base = try makeWorkingDraft()
        guard let localPool = base.binaryPoolFields else { throw FileMergeFailure.sessionUnavailable }
        let expectedLockCycleID = lockCycleID
        let expectedContentRevision = contentRevision
        let result = try await Task.detached(priority: .userInitiated) {
            try Self.mergeFile(data, key: key, sessionCompositeKey: compositeKey, sessionKey: sessionKey,
                               local: .init(rootGroup: base.rootGroup, meta: base.meta, binaryPoolFields: localPool))
        }.value

        guard expectedLockCycleID == lockCycleID, case .unlocked = sessionState else {
            throw FileMergeFailure.sessionUnavailable
        }
        return FileMergeProposal(result: result, base: base, lockCycleID: expectedLockCycleID,
                                 contentRevision: expectedContentRevision, openTimeSHA512: openTimeSHA512)
    }

    nonisolated private static func mergeFile(
        _ data: Data, key: FileMergeKey?, sessionCompositeKey: SymmetricKey, sessionKey: SymmetricKey, local: KDBXMerger.Side
    ) throws -> DatabaseFileMerge.Result {
        let compositeKey: SymmetricKey
        do {
            compositeKey = try key.map { try KDBXCrypto.compositeKey(password: $0.password, keyFileData: $0.keyFileData) } ?? sessionCompositeKey
        } catch {
            throw FileMergeFailure.keyFileUnreadable
        }
        let opened: KDBXParser.Opened
        do {
            guard try KDBXContainer.parseFileVersion(from: data).requiresReadOnlyMode == false else {
                throw FileMergeFailure.legacyFormat
            }
            opened = try KDBXParser.parse(data: data, compositeKey: compositeKey, sessionKey: sessionKey, kdfPolicy: .mainApp)
        } catch KDBXCrypto.CryptoError.hmacMismatch {
            throw FileMergeFailure.wrongKey
        } catch let failure as FileMergeFailure {
            throw failure
        } catch {
            throw FileMergeFailure.unreadable
        }
        do {
            return try DatabaseFileMerge.merge(
                local: local,
                remote: .init(rootGroup: opened.rootGroup, meta: opened.meta, binaryPoolFields: opened.header.innerHeaderBinaryFields),
                sessionKey: sessionKey
            )
        } catch is KDBXMerger.MergeError {
            throw FileMergeFailure.unreadable
        }
    }

    /// Saves exactly what `proposal` showed, against the version it was merged
    /// into. Until the saver reports a commit the session keeps its own tree,
    /// so a failure or a conflict leaves nothing behind.
    func saveFileMerge(_ proposal: FileMergeProposal) async throws -> FileMergeOutcome {
        revokePendingCloudRekey()
        do {
            try await writeFileMerge(proposal)
        } catch let warning where Self.isCommittedOrUnknownSave(warning) {
            return Self.tookEffect(warning) ? .savedWithWarning(message: warning.localizedDescription)
                : .unconfirmed(message: warning.localizedDescription)
        }
        await mergePendingLocalSaves()
        return .saved
    }

    /// A save that took effect or may have, so it must not be offered again.
    private static func isCommittedOrUnknownSave(_ error: Error) -> Bool {
        error is CloudSaveRecoveryWarning || error is SaveDurabilityWarning
            || error is SaveUnknownOutcomeWarning || error is SaveBookkeepingWarning
    }

    /// Whether a committed-or-unknown save certainly changed the database itself.
    private static func tookEffect(_ warning: Error) -> Bool {
        switch warning {
        case is SaveBookkeepingWarning: true
        case let warning as SaveDurabilityWarning: warning.scope != .sharedCopy
        case let warning as SaveUnknownOutcomeWarning: warning.scope == .recoveryRecord
        default: false
        }
    }

    private func writeFileMerge(_ proposal: FileMergeProposal) async throws {
        func requireUnchangedSession() throws {
            guard case .unlocked = sessionState, proposal.lockCycleID == lockCycleID else {
                throw FileMergeFailure.sessionUnavailable
            }
            guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
            guard proposal.contentRevision == contentRevision, proposal.openTimeSHA512 == openTimeSHA512 else {
                throw FileMergeFailure.databaseChanged
            }
        }
        try requireUnchangedSession()
        guard isReadyForFileMerge else { throw FileMergeFailure.unfinishedChanges }
        guard let compositeKey, let sessionKey else { throw FileMergeFailure.sessionUnavailable }

        let cloudKeyAction = databaseReference.isCloudBacked ? UUID() : nil
        if let cloudKeyAction {
            keyCommitPublicationPermit?.close()
            keyCommitPublicationActionID = cloudKeyAction
        }
        defer {
            if let cloudKeyAction, keyCommitPublicationActionID == cloudKeyAction { keyCommitPublicationActionID = nil }
        }
        isSaving = true
        saveError = nil
        defer { isSaving = false }

        try await refreshSameEpochKeyFilePreference()
        try requireUnchangedSession()

        let pool = proposal.result.binaryPoolFields
        let mergedDraft = DatabaseDraft(rootGroup: proposal.result.rootGroup, meta: proposal.result.meta,
                                        sessionKey: sessionKey, binaryPoolFields: pool)
        let authority = cloudKeyAction.map { CloudSaveAuthority(reference: databaseReference, actionID: $0,
            cycle: proposal.lockCycleID, ticket: CloudDatabaseSaver.SaveTicket()) }
        let saveResult: SaveResult
        switch databaseReference.source {
        case .local:
            saveResult = try await localSaveOperation(mergedDraft, databaseReference, compositeKey,
                                                      proposal.openTimeSHA512, nil, nil, nil)
        case .cloud:
            saveResult = try await CloudDatabaseSaver.$saveTicket.withValue(authority?.ticket) {
                try await cloudSaveOperation(mergedDraft, databaseReference, compositeKey, proposal.openTimeSHA512,
                                             nil, databaseReference.expectedCloudRevision, nil, nil)
            }
        }

        // Locked while the save ran: the next unlock reads what reached storage.
        func isCurrent() -> Bool {
            proposal.lockCycleID == lockCycleID && (cloudKeyAction == nil || keyCommitPublicationActionID == cloudKeyAction)
        }
        guard isCurrent() else { throw CancellationError() }

        switch saveResult {
        case .saved(let newSHA512, let expressKey, let localCommit),
             .committedWithoutConfirmedDurability(let newSHA512, let expressKey, let localCommit, _):
            if !databaseReference.isCloudBacked { replaceExpressUnlockKeyAfterSave(with: expressKey, sha512: newSHA512) }
            rememberCommittedCiphertext(localCommit)
            rootGroup = mergedDraft.rootGroup
            unlockedMeta = mergedDraft.meta
            binaryPool = BinaryPool(rawFields: pool)
            openTimeSHA512 = newSHA512
            draft = draftReplayingEditsArriving(after: proposal.base, onto: mergedDraft)
            if let cloudKeyAction {
                try await publishCloudExpressKeyAfterSave(expressKey, sha512: newSHA512, actionID: cloudKeyAction, authority: authority)
                guard isCurrent() else { throw CancellationError() }
            }
            refreshDatabaseReference()
            populateCredentialStoreIfNeeded(root: mergedDraft.rootGroup, skippingUnchangedPublication: true)
            refreshPendingUploadConflict()
            resetInactivityTimer()
            if saveResult.hasUnconfirmedDurability {
                if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
                throw SaveDurabilityWarning(scope: saveResult.warningScope)
            }
        case .indeterminate(let scope):
            if databaseReference.isCloudBacked { throw CloudSaveRecoveryWarning() }
            throw SaveUnknownOutcomeWarning(scope: scope)
        case .conflict:
            throw FileMergeFailure.fileChanged
        }
    }

    func refreshPendingUploadState() {
        guard case .unlocked = sessionState else { return }
        hasPendingCloudUploads = pendingUploadMarkerCheck(databaseReference)
        refreshPendingUploadConflict()
    }

    private func refreshPendingUploadConflict() {
        if databaseReference.cloudProviderKind == .googleDrive {
            driveUploadRecoveryIssue = pendingUploadRecovery.listMarkers(databaseReference.id).lazy
                .compactMap { CloudJournalDecision.driveUploadRecoveryIssue(for: $0.marker) }.first
        } else {
            driveUploadRecoveryIssue = nil
        }
        let hashes = databaseReference.isCloudBacked && isReadOnly == false
            ? PendingUploadRecovery.conflictedPayloadSHA512s(for: databaseReference, environment: pendingUploadRecovery)
            : []
        hasPendingUploadConflict = hashes.isEmpty == false
        if conflictedPendingUploadSHA512s != hashes { conflictedPendingUploadSHA512s = hashes }
        if databaseReference.isCloudBacked { cloudKeyCheck.refresh() }
    }

    func acknowledgeMergeSummary() {
        mergeSummaryMessage = nil
    }

    struct CloudMergeAuthentication: Sendable {
        let operationID: UUID
        let reference: DatabaseReference
        let sources: [PendingUploadQueue.StoredMarker]
        let remoteSHA512: Data
        private init(reference: DatabaseReference, sources: [PendingUploadQueue.StoredMarker], remoteSHA512: Data) {
            operationID = UUID()
            self.reference = reference
            self.sources = sources
            self.remoteSHA512 = remoteSHA512
        }
        struct SourceFailure: Error {
            let failure: DatabaseMergeFailure
            let location: PendingUploadRecovery.Location
        }
        nonisolated static func merging(reference: DatabaseReference, sources: [PendingUploadQueue.StoredMarker],
            remote: CloudSyncResolution, draft: DatabaseDraft, compositeKey: SymmetricKey, sessionKey: SymmetricKey,
            locations: [UUID: PendingUploadRecovery.Location] = [:]) async throws -> (KDBXMerger.Merged, Self) {
            guard !sources.isEmpty, remote.status == .current || remote.status == .downloaded,
                  reference.id == remote.reference.id,
                  reference.cloudSyncMetadata?.provider == remote.reference.cloudSyncMetadata?.provider,
                  reference.cloudSyncMetadata?.accountId == remote.reference.cloudSyncMetadata?.accountId,
                  reference.cloudSyncMetadata?.fileId == remote.reference.cloudSyncMetadata?.fileId,
                  sources.allSatisfy({ CloudJournalDecision.permitsAuthenticatedMergeSource($0, reference: reference) }) else { throw CloudSaveRecoveryWarning() }
            var root = draft.rootGroup
            var meta = draft.meta
            for source in sources {
                let data = try await Task.detached { try PendingUploadQueue.readImmutablePayload(source) }.value
                do {
                    let included = try await DatabaseViewModel.mergeRemoteOffMain(remoteData: data, compositeKey: compositeKey,
                        sessionKey: sessionKey, localRootGroup: root, localMeta: meta,
                        localBinaryPoolFields: draft.binaryPoolFields ?? [])
                    root = included.rootGroup
                    meta = included.meta
                } catch let failure as DatabaseMergeFailure {
                    throw SourceFailure(failure: failure, location: locations[source.id] ?? .cache)
                }
            }
            let merged = try await DatabaseViewModel.mergeRemoteOffMain(remoteData: remote.data,
                compositeKey: compositeKey, sessionKey: sessionKey, localRootGroup: root, localMeta: meta,
                localBinaryPoolFields: draft.binaryPoolFields ?? [])
            let digest = await Task.detached { FileDigest.sha512(remote.data) }.value
            return (merged, Self(reference: reference, sources: sources, remoteSHA512: digest))
        }
    }

    /// Parses the conflicting file and merges it into the local side, all off
    /// the main actor. Both sides share the live session key, so protected
    /// values graft across without a decrypt/reseal cycle.
    nonisolated private static func mergeRemoteOffMain(
        remoteData: Data,
        compositeKey: SymmetricKey,
        sessionKey: SymmetricKey,
        localRootGroup: KPGroup,
        localMeta: KPMeta,
        localBinaryPoolFields: [Data]
    ) async throws -> KDBXMerger.Merged {
        try await Task.detached(priority: .userInitiated) {
            let remote: KDBXParser.Opened
            do {
                remote = try KDBXParser.parse(
                    data: remoteData,
                    compositeKey: compositeKey,
                    sessionKey: sessionKey,
                    kdfPolicy: .mainApp
                )
            } catch {
                throw DatabaseMergeFailure.remoteUnreadable
            }
            // The writer is KDBX4-only, so a 3.1 remote could not be written
            // back even if it merged cleanly.
            guard remote.header.formatVersion.requiresReadOnlyMode == false else {
                throw DatabaseMergeFailure.remoteUnreadable
            }

            let outcome: KDBXMerger.Outcome
            do {
                outcome = try KDBXMerger.merge(
                    local: KDBXMerger.Side(
                        rootGroup: localRootGroup,
                        meta: localMeta,
                        binaryPoolFields: localBinaryPoolFields
                    ),
                    remote: KDBXMerger.Side(
                        rootGroup: remote.rootGroup,
                        meta: remote.meta,
                        binaryPoolFields: remote.header.innerHeaderBinaryFields
                    ),
                    sessionKey: sessionKey
                )
            } catch {
                // `protectedValueUnreadable` means the two sides were parsed
                // under different keys, which this call site rules out.
                throw DatabaseMergeFailure.sessionUnavailable
            }

            switch outcome {
            case .merged(let merged):
                return merged
            case .declined(let blockers):
                guard blockers.contains(.attachmentPoolDivergence) else {
                    throw DatabaseMergeFailure.sessionUnavailable
                }
                throw DatabaseMergeFailure.attachmentsDiverged
            }
        }.value
    }

    /// The edits that landed while the merge save was in flight, replayed onto
    /// the merged tree.
    ///
    /// Such an edit was applied to the *pre-merge* tree, so its draft cannot be
    /// saved as-is without writing the merge back out of the file; and its own
    /// `save()` no-oped on `isSaving`, so dropping it would lose it silently.
    /// Replaying just the tail leaves the user with exactly those edits
    /// unsaved, which the unsaved-changes banner then shows.
    private func draftReplayingEditsArriving(
        after base: DatabaseDraft,
        onto mergedDraft: DatabaseDraft
    ) -> DatabaseDraft? {
        guard let grown = draft,
              grown.pendingEdits.count > base.pendingEdits.count,
              Array(grown.pendingEdits.prefix(base.pendingEdits.count)) == base.pendingEdits
        else {
            return nil
        }

        var replayed = mergedDraft
        for edit in grown.pendingEdits.dropFirst(base.pendingEdits.count) {
            guard let next = try? replayed.apply(edit) else { return nil }
            replayed = next
        }
        return replayed
    }

    private static func mergeSummaryMessage(for summary: KDBXMerger.Summary) -> String {
        let changeCount = summary.entriesAdded + summary.entriesUpdated + summary.entriesMoved
            + summary.groupsAdded + summary.groupsUpdated + summary.groupsMoved
            + summary.historyItemsAdded + summary.deletionsApplied
            + summary.tombstonesDropped + summary.tombstonesAdded
            + summary.customIconsSpliced + summary.customIconsUpdated

        guard changeCount > 0 else {
            return String(localized: "The other copy had no new changes to add. Your changes were saved.")
        }
        return String(localized: "\(changeCount) changes from the other copy were combined with yours and saved.")
    }

    func reloadDiscardingDraft() async throws {
        try await guardLocalConflictAction()
        // A save in flight would land under the reloaded tree and baseline.
        guard isSaving == false, let compositeKey else {
            throw SaveError.saveContextUnavailable
        }

        let previousConflict = saveConflict
        let revision = contentRevision
        saveError = nil
        saveConflict = nil
        mergeFailure = nil
        mergeSummaryMessage = nil
        workspace.resetNavigation()
        searchText = ""
        let expectedLockCycleID = lockCycleID
        sessionState = .unlocking
        isReplacingOpenDatabase = true
        cloudSyncProgress = nil
        unlockStatusMessage = databaseReference.isCloudBacked
            ? Self.syncStatusMessage(for: databaseReference)
            : Self.decryptingStatusMessage

        let reloaded: ReloadedDatabase
        do {
            reloaded = try await reloadOperation(databaseReference, compositeKey)
        } catch let pending as CloudPendingMergeRequired {
            guard lockCycleID == expectedLockCycleID else { return }
            isReplacingOpenDatabase = false
            sessionState = .unlocked
            saveConflict = SaveConflict(remoteSHA512: FileDigest.sha512(pending.remoteData), remoteData: pending.remoteData)
            throw pending
        } catch {
            guard lockCycleID == expectedLockCycleID else { return }
            isReplacingOpenDatabase = false
            sessionState = .unlocked
            throw error
        }
        guard lockCycleID == expectedLockCycleID else { return }

        do {
            try await guardLocalConflictAction()
            guard lockCycleID == expectedLockCycleID else { return }
            if !databaseReference.isCloudBacked, contentRevision != revision { throw CancellationError() }
        } catch {
            guard lockCycleID == expectedLockCycleID else { return }
            isReplacingOpenDatabase = false
            sessionState = .unlocked
            var retainedConflict = previousConflict
            if pendingUploadMergeFailure?.offersLocalRecovery == true { retainedConflict?.requiresLocalRecovery = true }
            saveConflict = retainedConflict
            throw error
        }
        isReplacingOpenDatabase = false
        applyReloadedDatabase(reloaded)
        saveConflict = nil
        cloudSyncBannerText = nil
        if reloaded.cloudSyncStatus.map(Self.reachedCloud) == true {
            isCloudRefreshPending = false
        }
        failedAttempts = 0
        lockoutUntil = nil
        sessionState = .unlocked
        synchronizeSelections()
        startInactivityTimer()
    }

    /// Swaps the open database for a freshly parsed copy. Navigation and
    /// selection go back to the root: the new tree may no longer hold what
    /// they pointed at.
    private func applyReloadedDatabase(_ reloaded: ReloadedDatabase) {
        workspace.resetNavigation()
        installReloadedDatabase(reloaded)
    }

    private func installReloadedDatabase(_ reloaded: ReloadedDatabase) {
        rootGroup = reloaded.rootGroup
        databaseReference = reloaded.reference
        openedFormatVersion = reloaded.formatVersion
        sessionKey = reloaded.sessionKey
        unlockedMeta = reloaded.meta
        openTimeSHA512 = reloaded.openTimeSHA512
        authenticatedLocalCiphertext = reloaded.reference.isCloudBacked ? nil : reloaded.encryptedSnapshot
        pendingBookmarkRead = nil
        binaryPool = reloaded.binaryPool
        AttachmentPreviewFileStore.clear(owner: attachmentPreviewOwnerID)
        draft = nil
    }

    private nonisolated static func reachedCloud(_ status: CloudSyncResolution.Status) -> Bool {
        switch status {
        case .current, .downloaded:
            true
        case .refreshSkipped, .offlineCached, .disconnectedCached, .cachedWithError:
            false
        }
    }

    private func resetCloudSyncStatus() {
        isCloudRefreshPending = false
        openingSyncReachedCloud = false
        isSyncingCloud = false
        cloudSyncOutcome = nil
        hasPendingCloudUploads = false
        waitingCloudUpdate = nil
        appliedCloudUpdate = nil
        adoptsCloudCacheAgain = nil
    }

    var canSyncCloudNow: Bool {
        guard case .unlocked = sessionState else { return false }
        return databaseReference.isCloudBacked
            && isSyncingCloud == false
            && isSaving == false
            && isDirty == false
            && hasUnsavedEditor == false
    }

    /// Checks the cloud for a newer copy whatever the sync policy says, and
    /// replaces the open database with it when it differs from what was
    /// opened. Refuses while edits are unsaved, so a sync never discards
    /// them. Queued AutoFill changes are handed to the pending-upload drainer
    /// first; any it could not deliver stay queued and stay open here.
    func syncCloudNow() async {
        await performCloudSyncNow()
        if cloudSyncOutcome == .uploadsPending {
            await adoptChangedCloudCacheIfPossible()
        }
    }

    private func performCloudSyncNow() async {
        revokePendingCloudRekey()
        guard canSyncCloudNow, compositeKey != nil else { return }

        let expectedLockCycleID = lockCycleID
        isSyncingCloud = true
        cloudSyncOutcome = nil
        defer {
            if lockCycleID == expectedLockCycleID {
                isSyncingCloud = false
            }
        }

        if let pendingUploadDrain, pendingUploadMarkerCheck(databaseReference) {
            await pendingUploadDrain(databaseReference)
            guard lockCycleID == expectedLockCycleID else { return }
        }

        // A save that finishes during the round trip is newer than what was
        // fetched, and applying the fetch would roll it back, so ask again.
        // A save still in flight when the response arrives is waited out
        // first: until it lands, neither `openTimeSHA512` nor the stored
        // revision shows it, and merging the response's metadata ahead of
        // the save's own would keep the save's revision from being recorded.
        var observedOpenTimeSHA512: Data?
        var observedReference: DatabaseReference
        var resolution: CloudSyncResolution
        repeat {
            observedOpenTimeSHA512 = openTimeSHA512
            observedReference = databaseReference
            do {
                resolution = try await cloudRefreshOperation(databaseReference) { _ in }
            } catch {
                guard lockCycleID == expectedLockCycleID else { return }
                cloudSyncOutcome = .failed(CloudProviderError.message(for: error))
                return
            }
            guard lockCycleID == expectedLockCycleID else { return }
            await waitForInFlightSave()
            guard lockCycleID == expectedLockCycleID else { return }
        } while openTimeSHA512 != observedOpenTimeSHA512

        let capturedReference = observedReference
        guard expectedLockCycleID == lockCycleID, databaseReference == capturedReference else { return }
        let mergedReference = await Task.detached { [resolution, cloudMetadataWriteIO] in
            Self.publishCloudReadMetadata(resolution, observed: capturedReference, io: cloudMetadataWriteIO)
        }.value
        guard expectedLockCycleID == lockCycleID, databaseReference == capturedReference,
              openTimeSHA512 == observedOpenTimeSHA512 else { return }
        if let mergedReference { databaseReference = mergedReference }
        cloudSyncBannerText = resolution.bannerMessage
        hasPendingCloudUploads = pendingUploadMarkerCheck(databaseReference)

        guard Self.reachedCloud(resolution.status) else {
            cloudSyncOutcome = .failed(resolution.bannerMessage ?? CloudSyncIssue.networkUnavailable.localizedDescription)
            return
        }
        isCloudRefreshPending = false

        if !resolution.pendingUploadSources.isEmpty {
            guard CloudJournalDecision.admission(of: .merge, beside: resolution.pendingUploadSources) == .admitted else {
                cloudSyncOutcome = .failed(CloudSaveRecoveryWarning().localizedDescription)
                return
            }
            // Queued changes built on the copy the cloud still holds are only
            // waiting to upload; offering to merge or reload them is wrong.
            let remoteSHA512 = FileDigest.sha512(resolution.data)
            if resolution.pendingUploadSources.allSatisfy({
                $0.marker.isConflicted == false && $0.marker.remoteBaseSHA512 == remoteSHA512
            }) {
                cloudSyncOutcome = .uploadsPending
                return
            }
            saveConflict = SaveConflict(remoteSHA512: remoteSHA512, remoteData: resolution.data)
            cloudSyncOutcome = .updateWaitsForSave
            return
        }

        guard FileDigest.sha512(resolution.data) != openTimeSHA512 else {
            cloudSyncOutcome = .upToDate
            return
        }

        guard isDirty == false, hasUnsavedEditor == false, isSaving == false else {
            cloudSyncOutcome = .updateWaitsForSave
            return
        }

        guard sessionUsesHardwareKey == false else {
            cloudSyncOutcome = .updateWaitsForUnlock
            return
        }
        // Read now, not before the round trip: a master-key change can have
        // finished during it.
        guard let compositeKey else { return }

        // Replaced the way the conflict reload does it: `.unlocking` tears
        // the workspace down, so no open editor outlives the tree and session
        // key it took its snapshot from.
        sessionState = .unlocking
        isReplacingOpenDatabase = true
        openingSyncReachedCloud = true
        unlockStatusMessage = Self.decryptingStatusMessage
        let reloaded: ReloadedDatabase
        do {
            reloaded = try await Self.parseReloadedDatabase(
                data: resolution.data,
                reference: databaseReference,
                compositeKey: compositeKey,
                cloudSyncStatus: resolution.status
            )
        } catch {
            guard lockCycleID == expectedLockCycleID else { return }
            isReplacingOpenDatabase = false
            sessionState = .unlocked
            cloudSyncOutcome = .failed(error.localizedDescription)
            return
        }
        guard lockCycleID == expectedLockCycleID else { return }

        isReplacingOpenDatabase = false
        applyReloadedDatabase(reloaded)
        sessionState = .unlocked
        synchronizeSelections()
        refreshCredentialStoreForCurrentTreeIfNeeded()
        cloudSyncOutcome = .updated
    }

    /// Why a newer cloud copy is waiting, while the session still shows the older one.
    /// Every save, reload and merge moves `openTimeSHA512` and so ends it.
    var cloudUpdateHold: CloudUpdateHold? {
        guard case .unlocked = sessionState, isSaving == false, saveConflict == nil, let waitingCloudUpdate,
              waitingCloudUpdate.openTimeSHA512 == openTimeSHA512 else { return nil }
        return waitingCloudUpdate.hold
    }

    var cloudProviderName: String {
        databaseReference.cloudProviderKind?.displayName ?? String(localized: "cloud")
    }

    func dismissAppliedCloudUpdate(_ update: AppliedCloudUpdate) {
        if appliedCloudUpdate == update { appliedCloudUpdate = nil }
    }

    private func adoptWaitingCloudUpdate() {
        guard waitingCloudUpdate?.hold == .editing else { return }
        Task { await adoptChangedCloudCacheIfPossible(.cloudDownload) }
    }

    private var blocksCloudCacheAdoption: Bool {
        isDirty || hasUnsavedEditor || openEditorIDs.isEmpty == false
    }

    /// Opens the shared cached copy in place of the open tree when something
    /// outside this session replaced it: an AutoFill save, or the foreground
    /// refresh downloading a newer cloud copy. Only a session with nothing
    /// unsaved and no open editor is replaced; the cache is exactly what a
    /// fresh unlock would open, queued AutoFill changes included. The copy is
    /// parsed while the old tree stays usable, and the screen stays where it is.
    @discardableResult
    func adoptChangedCloudCacheIfPossible(_ change: CloudCacheChange = .thisDevice) async -> Bool {
        guard isAdoptingChangedCloudCache == false else {
            if adoptsCloudCacheAgain != .cloudDownload { adoptsCloudCacheAgain = change }
            return false
        }
        isAdoptingChangedCloudCache = true
        let adopted = await adoptChangedCloudCache(change)
        isAdoptingChangedCloudCache = false
        guard let next = adoptsCloudCacheAgain else { return adopted }
        adoptsCloudCacheAgain = nil
        let adoptedAgain = await adoptChangedCloudCacheIfPossible(next)
        return adopted || adoptedAgain
    }

    private func adoptChangedCloudCache(_ change: CloudCacheChange) async -> Bool {
        guard case .unlocked = sessionState, databaseReference.isCloudBacked,
              isSyncingCloud == false, isSaving == false, saveConflict == nil, let compositeKey else { return false }
        let expectedLockCycleID = lockCycleID
        let observedReference = databaseReference
        let observedOpenTimeSHA512 = openTimeSHA512

        let cacheURL = DatabaseListStore.cacheLocation(for: observedReference)
        // The commit lock is held by every save that replaces the cache and
        // publishes its head, so the bytes and the stored head read together.
        let cached = await Task.detached(priority: .userInitiated) { () -> (data: Data, sha512: Data, stored: DatabaseReference)? in
            try? PendingUploadQueue.withCommitLock(for: observedReference.id) {
                guard let stored = DatabaseListStore.databases.first(where: { $0.id == observedReference.id }) else { return nil }
                let data = try CoordinatedFileReader.readData(from: cacheURL)
                return (data, FileDigest.sha512(data), stored)
            }
        }.value
        // A save, sync, lock or reference change during an await below leaves nothing to replace.
        func isUnchanged() -> Bool {
            guard case .unlocked = sessionState else { return false }
            return lockCycleID == expectedLockCycleID && databaseReference == observedReference
                && openTimeSHA512 == observedOpenTimeSHA512
                && isSyncingCloud == false && isSaving == false && saveConflict == nil
        }
        guard let cached, cached.sha512 != observedOpenTimeSHA512,
              Self.cloudIdentityMatches(cached.stored, observedReference), isUnchanged() else { return false }

        func wait(_ hold: CloudUpdateHold) {
            guard change == .cloudDownload else { return }
            waitingCloudUpdate = WaitingCloudUpdate(hold: hold, cacheSHA512: cached.sha512, openTimeSHA512: observedOpenTimeSHA512)
        }
        guard sessionUsesHardwareKey == false else {
            wait(.hardwareKey)
            return false
        }
        guard blocksCloudCacheAdoption == false else {
            wait(.editing)
            return false
        }
        if let waitingCloudUpdate, waitingCloudUpdate.hold.isFinalForCopy, waitingCloudUpdate.cacheSHA512 == cached.sha512 {
            return false
        }

        let includesProtectedFields = searchesProtectedFields
        let reloaded: ReloadedDatabase
        let indexes: DerivedIndexes
        do {
            reloaded = try await Self.parseReloadedDatabase(
                data: cached.data,
                reference: observedReference,
                compositeKey: compositeKey,
                cloudSyncStatus: nil
            )
            let root = reloaded.rootGroup
            indexes = await Task.detached(priority: .utility) {
                Self.buildDerivedIndexes(root: root, includesProtectedFields: includesProtectedFields)
            }.value
        } catch {
            if isUnchanged() {
                wait(DatabaseOpenFailure.classify(error, isCloudBacked: true).isAuthenticationFailure ? .differentKey : .unreadable)
            }
            return false
        }
        guard isUnchanged() else { return false }
        guard blocksCloudCacheAdoption == false else {
            wait(.editing)
            return false
        }

        // The stored head and revision describe the adopted bytes, as on unlock.
        var adoptedReference = databaseReference
        adoptedReference.source = cached.stored.source
        let shownEntryID = workspace.shownEntryID
        let shownEntry = shownEntryID.flatMap { entry(withID: $0) }
        let recycledBefore = (entries: recycleBinEntryIDs, groups: recycleBinGroupIDs)
        prebuiltDerivedIndexes = (reloaded.rootGroup, indexes)
        installReloadedDatabase(reloaded)
        databaseReference = adoptedReference
        workspace.leaveScreens(
            groupIsGone: { groupIndex[$0] == nil || (recycleBinGroupIDs.contains($0) && recycledBefore.groups.contains($0) == false) },
            tagIsGone: { tagEntryIDs[$0] == nil },
            entryIsRecycled: { recycleBinEntryIDs.contains($0) && recycledBefore.entries.contains($0) == false }
        )
        waitingCloudUpdate = nil
        if change == .cloudDownload {
            let entryChanged = shownEntryID != nil && workspace.shownEntryID == shownEntryID
                && shownEntryID.flatMap { entry(withID: $0) }.map { $0.lastModificationTime != shownEntry?.lastModificationTime } == true
            appliedCloudUpdate = AppliedCloudUpdate(date: nowProvider(), changedShownEntry: entryChanged)
        }
        synchronizeSelections()
        refreshCredentialStoreForCurrentTreeIfNeeded()
        refreshPendingUploadState()
        return true
    }

    /// Same cloud file and master-key epoch: a rekey or relink elsewhere
    /// needs a fresh unlock, not an adopted cache.
    private static func cloudIdentityMatches(_ stored: DatabaseReference, _ session: DatabaseReference) -> Bool {
        guard let storedMetadata = stored.cloudSyncMetadata, let sessionMetadata = session.cloudSyncMetadata else { return false }
        return stored.id == session.id
            && storedMetadata.provider == sessionMetadata.provider
            && storedMetadata.accountId == sessionMetadata.accountId
            && storedMetadata.fileId == sessionMetadata.fileId
            && storedMetadata.keyEpoch == sessionMetadata.keyEpoch
            && stored.lastMasterKeyChangeAt == session.lastMasterKeyChangeAt
    }

    func waitForInFlightSave() async {
        while isSaving {
            await withCheckedContinuation { saveCompletionWaiters.append($0) }
        }
    }

    /// Sync Now's result in words. A cloud copy with nothing newer is not
    /// "up to date" while this device still holds changes it lacks.
    var cloudSyncOutcomeMessage: String? {
        guard let cloudSyncOutcome else { return nil }
        if cloudSyncOutcome == .upToDate, hasPendingCloudUploads {
            let providerName = databaseReference.cloudProviderKind?.displayName ?? String(localized: "cloud")
            return String(localized: "No newer copy on \(providerName).")
        }
        return cloudSyncOutcome.message
    }

    func dismissCloudSyncOutcome() {
        cloudSyncOutcome = nil
    }

    /// Selects an entry in its own group, as the macOS menu bar quick search's
    /// Open in KeeForge does. The search query is left alone: on iPad, clearing
    /// it would make the workspace drop the selection again.
    func revealEntry(_ entryID: UUID) {
        guard case .unlocked = sessionState, let groupID = parentGroupID(forEntryID: entryID) else { return }
        workspace.selectedGroupID = groupID
        workspace.selectedEntryID = entryID
    }

    func setReadOnly(_ isReadOnly: Bool) {
        DatabaseListStore.setReadOnly(isReadOnly, for: databaseReference)
        refreshDatabaseReference()
        if self.isReadOnly {
            workspace.endEntrySelection()
        }
        refreshPendingUploadConflict()
    }

    func setCloudSyncPolicy(_ policy: CloudSyncPolicy) {
        DatabaseListStore.setCloudSyncPolicy(policy, for: databaseReference)
        refreshDatabaseReference()
    }

    /// Where AutoFill will create new entries in this database as it stands
    /// now, so the setting shows the fallback when the chosen group is gone.
    var autoFillDestinationGroup: KPGroup? {
        _ = contentRevision
        guard let currentRootGroup else { return nil }
        return AutoFillSaveCoordinator.destinationGroup(
            in: currentRootGroup,
            preferredGroupID: databaseReference.autoFillDestinationGroupID
        )
    }

    func setAutoFillDestinationGroupID(_ groupID: UUID) {
        DatabaseListStore.setAutoFillDestinationGroupID(groupID, for: databaseReference)
        refreshDatabaseReference()
    }

    func setNickname(_ nickname: String?) {
        DatabaseListStore.setNickname(nickname, for: databaseReference.id)
        refreshDatabaseReference()
    }

    // MARK: - Inactivity Timer

    func startInactivityTimer() {
        let timeout = SettingsService.autoLockTimeout
        backgroundEnteredAt = nil

        switch timeout {
        case .never:
            cancelInactivityTimer()
        #if os(iOS)
        case .immediately:
            cancelInactivityTimer()
            inactivityDeadline = nowProvider()
        #endif
        case .thirtySeconds, .oneMinute, .fiveMinutes:
            guard let seconds = timeout.seconds else { return }
            scheduleInactivityTimer(until: nowProvider().addingTimeInterval(seconds))
        }
    }

    func cancelInactivityTimer(clearDeadline: Bool = true) {
        inactivityTimer?.invalidate()
        inactivityTimer = nil
        inactivityTimerInterval = nil
        if clearDeadline {
            inactivityDeadline = nil
        }
    }

    func resetInactivityTimer() {
        guard case .unlocked = sessionState else { return }
        startInactivityTimer()
    }

    func handleSceneDidEnterBackground() {
        secretAccess.invalidate()
        if activeUnlockAttempt != nil {
            // An unlock still running (a YubiKey that has not answered, a slow
            // KDF) would otherwise finish behind the lock asked for here.
            #if os(iOS)
            if SettingsService.lockOnBackground {
                lock(preservingClipboard: true, cause: .background)
            } else {
                unlockAttemptBackgroundedAt = nowProvider()
            }
            #else
            lock(cause: .background)
            #endif
            return
        }
        guard isSessionOpen else { return }

        #if os(iOS)
        if SettingsService.lockOnBackground {
            // Scene phase cannot tell an app switch from a device lock, so iOS
            // keeps the pasteboard (#34) and a copy can outlive a screen lock
            // by up to the clipboard-clear timeout.
            lockRequest(preservingClipboard: true, cause: .background)
            return
        }

        backgroundEnteredAt = nowProvider()
        cancelInactivityTimer(clearDeadline: false)
        #else
        // macOS reaches this only from `MacLockMonitor`, which has already
        // applied `SettingsService.macLockPolicy` and whose triggers all mean
        // the user walked away. Locking here is the macOS security guarantee
        // (`KeeForgeMac/SECURITY.md`), so it must never depend on
        // `lockOnBackground` — an iOS-only setting the Mac never renders and
        // cannot repair. The clipboard is scrubbed too: macOS has no expiring,
        // device-local copy (`KeeForgeMac/SECURITY.md`).
        lockRequest(cause: .background)
        #endif
    }

    #if os(macOS)
    func handleMacAppDidBecomeActive() {
        guard isSessionOpen, let inactivityDeadline else { return }
        switch SettingsService.autoLockTimeout {
        case .never:
            return
        case .thirtySeconds, .oneMinute, .fiveMinutes:
            if nowProvider() >= inactivityDeadline {
                lockRequest(cause: .inactivity(SettingsService.autoLockTimeout))
            } else {
                scheduleInactivityTimer(until: inactivityDeadline)
            }
        }
    }
    #endif

    func handleSceneDidBecomeActive() {
        guard isSessionOpen else {
            // An attempt still running now finishes in the foreground.
            unlockAttemptBackgroundedAt = nil
            return
        }

        guard backgroundEnteredAt != nil else {
            resetInactivityTimer()
            return
        }

        backgroundEnteredAt = nil

        switch SettingsService.autoLockTimeout {
        case .never:
            startInactivityTimer()
        #if os(iOS)
        case .immediately:
            lockRequest(cause: .inactivity(.immediately))
        #endif
        case .thirtySeconds, .oneMinute, .fiveMinutes:
            guard let inactivityDeadline else {
                startInactivityTimer()
                return
            }

            if nowProvider() >= inactivityDeadline {
                lockRequest(cause: .inactivity(SettingsService.autoLockTimeout))
            } else {
                scheduleInactivityTimer(until: inactivityDeadline)
            }
        }
    }

    private func scheduleInactivityTimer(until deadline: Date) {
        cancelInactivityTimer(clearDeadline: false)
        inactivityDeadline = deadline

        let remaining = deadline.timeIntervalSince(nowProvider())
        guard remaining > 0 else { return }

        inactivityTimerInterval = remaining
        inactivityTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lockRequest(cause: .inactivity(SettingsService.autoLockTimeout))
            }
        }
    }

    @discardableResult
    func refreshSharedDatabaseCacheIfPossible() -> Task<Void, Never>? {
        let expectedLockCycleID = lockCycleID
        let databaseReference = self.databaseReference
        let cloudMetadataWriteIO = self.cloudMetadataWriteIO
        let cloudSyncOperation = self.cloudSyncOperation
        if databaseReference.isCloudBacked, databaseReference.cloudSyncPolicy == .manual {
            return nil
        }
        let compositeKeyForStoreRefresh: SymmetricKey?

        if case .unlocked = sessionState,
           SettingsService.quickAutoFillEnabled,
           let compositeKey {
            compositeKeyForStoreRefresh = compositeKey
        } else {
            compositeKeyForStoreRefresh = nil
        }

        return Task.detached(priority: .utility) {
            // See `cacheDatabaseCopyForLocalDatabase`. Checked here because the owner flock can wait on file-provider IO.
            if databaseReference.isCloudBacked == false, PendingLocalSaveStore.hasSaves(for: databaseReference.id) {
                _ = await self.mergePendingLocalSaves()
                return
            }
            do {
                let fingerprint = databaseReference.isCloudBacked
                    ? nil
                    : try Self.makeSharedCacheRefreshFingerprint(for: databaseReference)
                let refreshStart = Date.now
                let shouldRefresh = await MainActor.run { () -> Bool in
                    if databaseReference.isCloudBacked {
                        guard self.lockCycleID == expectedLockCycleID,
                              self.databaseReference == databaseReference else { return false }
                    }
                    guard self.isRefreshingSharedCache == false else { return false }
                    if let fingerprint {
                        guard self.lastSharedCacheRefreshFingerprint != fingerprint else { return false }
                    } else if let lastSharedCacheRefreshAt = self.lastSharedCacheRefreshAt,
                              refreshStart.timeIntervalSince(lastSharedCacheRefreshAt) < Self.sharedCloudRefreshMinimumInterval {
                        return false
                    }
                    self.isRefreshingSharedCache = true
                    return true
                }
                guard shouldRefresh else { return }
                defer {
                    Task { @MainActor in
                        self.isRefreshingSharedCache = false
                    }
                }

                let data: Data

                if databaseReference.isCloudBacked {
                    let resolution = try await cloudSyncOperation(databaseReference) { _ in }
                    data = resolution.data
                    let mergedReference = Self.publishCloudReadMetadata(resolution, observed: databaseReference, io: cloudMetadataWriteIO)
                    let accepted = await MainActor.run { () -> Bool in
                        guard self.lockCycleID == expectedLockCycleID,
                              self.databaseReference == databaseReference else { return false }
                        if Self.reachedCloud(resolution.status) {
                            self.cloudSyncBannerText = nil
                            self.isCloudRefreshPending = false
                        } else if Self.isCloudReconnectMessage(resolution.bannerMessage) {
                            // Nobody asked for this check, so only a failure the user must fix shows.
                            self.cloudSyncBannerText = resolution.bannerMessage
                        }
                        if let mergedReference { self.databaseReference = mergedReference }
                        return true
                    }
                    guard accepted else { return }
                    if Self.reachedCloud(resolution.status), await self.adoptChangedCloudCacheIfPossible(.cloudDownload) {
                        // The adopted tree already refreshed the credential store.
                        await MainActor.run { self.lastSharedCacheRefreshAt = refreshStart }
                        return
                    }
                } else {
                    let lease = try PendingLocalSaveStore.captureCacheReadLease(for: databaseReference)
                    guard let url = DatabaseListStore.resolveDatabaseURL(for: databaseReference, renewBookmark: false) else { return }
                    data = try Self.readSecurityScopedData(from: url)
                    guard PendingLocalSaveStore.permitsPublishingReadCopy(sha512: FileDigest.sha512(data), for: databaseReference.id) else { return }
                    try LocalDatabaseSaver.cacheLocalSnapshot(data, for: databaseReference, lease: lease)
                }

                if let compositeKeyForStoreRefresh {
                    let refreshedRoot = try KDBXParser.parse(
                        data: data,
                        compositeKey: compositeKeyForStoreRefresh,
                        sessionKey: SymmetricKey(size: .bits256),
                        kdfPolicy: .mainApp
                    ).rootGroup
                    await self.refreshCredentialStoreIfStillUnlocked(
                        with: refreshedRoot,
                        expectedLockCycleID: expectedLockCycleID
                    )
                }

                await MainActor.run {
                    self.lastSharedCacheRefreshFingerprint = fingerprint
                    self.lastSharedCacheRefreshAt = refreshStart
                }
            } catch {
                return
            }
        }
    }

    /// Every tree change bumps `contentRevision`, so an order cached under the
    /// same revision, sort and listed IDs is still the order a sort would give.
    private var sortGeneration: SortedOrderCache.Generation {
        SortedOrderCache.Generation(contentRevision: contentRevision, sortOrder: sortOrder, ascending: sortAscending)
    }

    /// `groups` must come from the current tree: the order is cached by their IDs.
    func sortedGroups(_ groups: [KPGroup]) -> [KPGroup] {
        let asc = sortAscending
        let ordered: [KPGroup]
        switch sortOrder {
        case .title:
            ordered = sortedGroupOrders.sorted(groups, generation: sortGeneration) {
                let result = $0.name.localizedCaseInsensitiveCompare($1.name)
                return asc ? result == .orderedAscending : result == .orderedDescending
            }
        case .createdDate:
            ordered = sortedGroupOrders.sorted(groups, generation: sortGeneration) {
                let first = $0.creationTime ?? .distantPast
                let second = $1.creationTime ?? .distantPast
                return asc ? first < second : first > second
            }
        case .modifiedDate:
            ordered = sortedGroupOrders.sorted(groups, generation: sortGeneration) {
                let first = $0.lastModificationTime ?? .distantPast
                let second = $1.lastModificationTime ?? .distantPast
                return asc ? first < second : first > second
            }
        case .databaseOrder:
            ordered = groups
        }
        return Self.pinningRecycleBinLast(ordered, recycleBinID: currentRootGroup?.recycleBinUUID)
    }

    /// The bin is a fixed landmark rather than one folder among many, so it
    /// keeps the bottom slot no matter which sort order or direction is active —
    /// the placement most KeePass apps use.
    private static func pinningRecycleBinLast(_ groups: [KPGroup], recycleBinID: UUID?) -> [KPGroup] {
        guard let recycleBinID,
              let index = groups.firstIndex(where: { $0.id == recycleBinID }),
              index != groups.count - 1 else {
            return groups
        }
        var pinned = groups
        pinned.append(pinned.remove(at: index))
        return pinned
    }

    /// `entries` must come from the current tree: the order is cached by their IDs.
    func sortedEntries(_ entries: [KPEntry]) -> [KPEntry] {
        let asc = sortAscending
        switch sortOrder {
        case .title:
            return sortedEntryOrders.sorted(entries, generation: sortGeneration) {
                var result = $0.title.localizedCaseInsensitiveCompare($1.title)
                if result == .orderedSame {
                    result = $0.username.localizedCaseInsensitiveCompare($1.username)
                }
                return asc ? result == .orderedAscending : result == .orderedDescending
            }
        case .createdDate:
            return sortedEntryOrders.sorted(entries, generation: sortGeneration) {
                let first = $0.creationTime ?? .distantPast
                let second = $1.creationTime ?? .distantPast
                return asc ? first < second : first > second
            }
        case .modifiedDate:
            return sortedEntryOrders.sorted(entries, generation: sortGeneration) {
                let first = $0.lastModificationTime ?? .distantPast
                let second = $1.lastModificationTime ?? .distantPast
                return asc ? first < second : first > second
            }
        case .databaseOrder:
            return entries
        }
    }

    var cachedSortOrderCount: Int {
        sortedEntryOrders.count + sortedGroupOrders.count
    }

    var cachedPasswordStrengthCount: Int {
        listPasswordStrengths.count
    }

    func populateCredentialStoreIfUnlocked() {
        guard let root = rootGroup else { return }
        populateCredentialStoreIfNeeded(root: root)
    }

    func entryCount(forGroupID groupID: UUID) -> Int {
        _ = contentRevision
        return groupEntryCounts[groupID] ?? 0
    }

    nonisolated static func credentialStoreEntries(from root: KPGroup) -> [KPEntry] {
        let entries = root.autoFillEntries(excludingGroupID: root.recycleBinUUID)
        return entries.filter { !$0.isExpired() && ($0.hasPassword || $0.hasPasskey) }
    }

    static func savedSortOrder() -> SortOrder {
        guard let raw = UserDefaults.standard.string(forKey: sortOrderKey) else { return .title }
        return SortOrder(rawValue: raw) ?? .title
    }

    static func persistSortOrder(_ order: SortOrder) {
        UserDefaults.standard.set(order.rawValue, forKey: sortOrderKey)
    }

    static func savedSortAscending() -> Bool {
        if UserDefaults.standard.object(forKey: sortAscendingKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: sortAscendingKey)
    }

    static func persistSortAscending(_ ascending: Bool) {
        UserDefaults.standard.set(ascending, forKey: sortAscendingKey)
    }

    // MARK: - Private

    /// Shared with tests so status-message assertions stay locale-agnostic.
    static func syncStatusMessage(for reference: DatabaseReference) -> String {
        let providerName = reference.cloudProviderKind?.displayName ?? String(localized: "cloud")
        return String(localized: "Syncing with \(providerName)...")
    }

    private struct UnlockPayload: Sendable {
        let rootGroup: KPGroup
        let meta: KPMeta
        let formatVersion: KDBXContainer.FileVersion
        let openTimeSHA512: Data
        let binaryPool: BinaryPool
        var expressKey: ExpressUnlockKey?
        /// The stored express key opened this version, so the stored key opens it too.
        var usedCachedExpressKey = false
        var encryptedSnapshot: Data? = nil
        var derivedIndexes: DerivedIndexes? = nil
        /// What a save of this version reuses instead of parsing it again.
        var innerHeader: LocalDatabaseSaver.InnerHeaderFields? = nil
    }

    nonisolated private static func openForUnlock(
        data: Data,
        sha512: Data?,
        compositeKey: SymmetricKey,
        sessionKey: SymmetricKey,
        expressKey: ExpressUnlockKey?,
        usesHardwareKey: Bool,
        includesProtectedFields: Bool
    ) async throws -> UnlockPayload {
        try await Task.detached(priority: .userInitiated) {
            let signpost = PerformanceSignpost.begin(.unlockDecryptAndParse)
            defer { signpost.end() }
            let openTimeSHA512 = sha512 ?? FileDigest.sha512(data)
            // A hardware-key composite key carries the YubiKey response. Its
            // KDF output is never reused or stored, or quick unlock would
            // open the database without the YubiKey.
            if usesHardwareKey {
                let parsed = try KDBXParser.parse(
                    data: data,
                    compositeKey: compositeKey,
                    sessionKey: sessionKey,
                    kdfPolicy: .mainApp
                )
                return UnlockPayload(
                    rootGroup: parsed.rootGroup,
                    meta: parsed.meta,
                    formatVersion: parsed.header.formatVersion,
                    openTimeSHA512: openTimeSHA512,
                    binaryPool: BinaryPool(rawFields: parsed.header.innerHeaderBinaryFields), encryptedSnapshot: data,
                    derivedIndexes: buildDerivedIndexes(root: parsed.rootGroup, includesProtectedFields: includesProtectedFields),
                    innerHeader: .init(readFrom: parsed.header)
                )
            }

            let opened = try ExpressUnlock.parse(
                data: data,
                compositeKey: compositeKey,
                cachedKey: expressKey,
                sessionKey: sessionKey,
                kdfPolicy: .mainApp
            )
            return UnlockPayload(
                rootGroup: opened.rootGroup,
                meta: opened.meta,
                formatVersion: opened.header.formatVersion,
                openTimeSHA512: openTimeSHA512,
                binaryPool: BinaryPool(rawFields: opened.header.innerHeaderBinaryFields),
                expressKey: opened.keyToStore, usedCachedExpressKey: opened.usedCachedKey, encryptedSnapshot: data,
                derivedIndexes: buildDerivedIndexes(root: opened.rootGroup, includesProtectedFields: includesProtectedFields),
                innerHeader: .init(readFrom: opened.header)
            )
        }.value
    }

    private func beginNewLockCycle() {
        pendingCloudRekey = nil
        if keyCommitPublicationPermit?.lockCycleID == lockCycleID { keyCommitPublicationPermit?.close() }
        authenticatedLocalCiphertext = nil
        pendingBookmarkRead = nil
        lockCycleID += 1
    }

    /// The search, tag, path and AutoFill-exclusion indexes over one tree.
    /// A pure value, so unlock builds it off the main actor with the parse.
    struct DerivedIndexes: Sendable {
        var entryIndex: [UUID: KPEntry] = [:]
        var groupIndex: [UUID: KPGroup] = [:]
        var groupEntryCounts: [UUID: Int] = [:]
        var searchIndex: EntrySearchIndex
        var liveEntries: [KPEntry] = []
        var liveGroupCount = 0
        var tagEntryIDs: [String: [UUID]] = [:]
        var groupInheritedTags: [UUID: [String]] = [:]
        var entryParentGroupIDs: [UUID: UUID] = [:]
        var entryFolderPaths: [UUID: [FolderPathGroup]] = [:]
        var recycleBinEntryIDs = Set<UUID>()
        var recycleBinGroupIDs = Set<UUID>()
        var autoFillExcludedGroupIDs = Set<UUID>()

        init(includesProtectedFields: Bool) {
            searchIndex = EntrySearchIndex(includesProtectedFields: includesProtectedFields)
        }
    }

    /// Indexes built off the main actor for the tree the next rebuild will
    /// see, used only while that tree and the protected-fields setting match.
    @ObservationIgnored private var prebuiltDerivedIndexes: (root: KPGroup, indexes: DerivedIndexes)?
    /// Full index builds on this session's main actor, for tests.
    @ObservationIgnored private(set) var derivedStateRebuildCount = 0

    private func rebuildDerivedState() {
        let signpost = PerformanceSignpost.begin(.derivedStateRebuild)
        defer { signpost.end() }
        fieldReferenceResolver = nil
        let prebuilt = prebuiltDerivedIndexes
        prebuiltDerivedIndexes = nil
        guard let root = currentRootGroup else {
            applyDerivedIndexes(DerivedIndexes(includesProtectedFields: searchesProtectedFields))
            searchResults = []
            contentRevision += 1
            workspace.clearSelection()
            return
        }

        if let prebuilt, draft == nil, prebuilt.root === root,
           prebuilt.indexes.searchIndex.includesProtectedFields == searchesProtectedFields {
            applyDerivedIndexes(prebuilt.indexes)
        } else {
            derivedStateRebuildCount += 1
            applyDerivedIndexes(Self.buildDerivedIndexes(root: root, includesProtectedFields: searchesProtectedFields))
        }
        contentRevision += 1
        synchronizeSelections()
        updateSearchResults()
    }

    /// The tree behind the derived state changed without a rebuild because
    /// the indexes already describe it: observers still see a new revision.
    private func noteUnchangedDerivedTree() {
        fieldReferenceResolver = nil
        contentRevision += 1
    }

    private func applyDerivedIndexes(_ indexes: DerivedIndexes) {
        entryIndex = indexes.entryIndex
        groupIndex = indexes.groupIndex
        groupEntryCounts = indexes.groupEntryCounts
        searchIndex = indexes.searchIndex
        liveEntries = indexes.liveEntries
        liveGroupCount = indexes.liveGroupCount
        tagEntryIDs = indexes.tagEntryIDs
        groupInheritedTags = indexes.groupInheritedTags
        entryParentGroupIDs = indexes.entryParentGroupIDs
        entryFolderPaths = indexes.entryFolderPaths
        recycleBinEntryIDs = indexes.recycleBinEntryIDs
        recycleBinGroupIDs = indexes.recycleBinGroupIDs
        autoFillExcludedGroupIDs = indexes.autoFillExcludedGroupIDs
    }

    nonisolated private static func visibleRootGroupID(of root: KPGroup) -> UUID {
        if root.entries.isEmpty, root.groups.count == 1 {
            return root.groups[0].id
        }
        return root.id
    }

    nonisolated static func buildDerivedIndexes(root: KPGroup, includesProtectedFields: Bool) -> DerivedIndexes {
        var next = DerivedIndexes(includesProtectedFields: includesProtectedFields)
        let recycleBinID = root.recycleBinUUID
        let visibleRootID = visibleRootGroupID(of: root)

        @discardableResult
        func index(
            group: KPGroup,
            includeInSearch: Bool,
            autoFillEnabled: Bool,
            inheritedTags: [String],
            folderPath: [FolderPathGroup]
        ) -> Int {
            next.groupIndex[group.id] = group
            if includeInSearch == false, group.id != recycleBinID {
                next.recycleBinGroupIDs.insert(group.id)
            }
            if includeInSearch, group.id != root.id, group.id != visibleRootID {
                next.liveGroupCount += 1
            }

            // Mirrors `KPGroup.autoFillEntries`: an absent element or `.inherit`
            // takes the parent's answer, an explicit value overrides it.
            let resolvedAutoFillEnabled = group.searchingEnabled?.boolValue ?? autoFillEnabled
            if resolvedAutoFillEnabled == false {
                next.autoFillExcludedGroupIDs.insert(group.id)
            }

            // Group tags resolve once per GROUP, never per entry: this group's
            // own tags append to the ancestors' accumulated list (root-most
            // first), and the result feeds every live entry below. A recycled
            // subtree still accumulates, but its entries never take the
            // `includeInSearch` branch, so recycle-bin-only tags (including
            // the bin group's own) never reach the tag index or search text.
            let accumulatedTags = group.tags.isEmpty ? inheritedTags : inheritedTags + group.tags
            // Only branches that actually carry a group tag get an entry, so
            // the common untagged database stores nothing here. Recycled
            // groups are recorded too: the editor asks about live locations
            // only, and skipping them would need a second condition to earn
            // nothing.
            if accumulatedTags.isEmpty == false {
                next.groupInheritedTags[group.id] = accumulatedTags
            }

            var totalEntryCount = 0
            for entry in group.entries {
                next.entryIndex[entry.id] = entry
                next.entryParentGroupIDs[entry.id] = group.id
                if folderPath.isEmpty == false {
                    next.entryFolderPaths[entry.id] = folderPath
                }
                totalEntryCount += 1
                if includeInSearch {
                    next.liveEntries.append(entry)
                    let tags = Self.effectiveTags(for: entry, inheritedGroupTags: accumulatedTags)
                    // A disabled `<EnableSearching>` hides the entry from the
                    // search corpus (KeePass's reading of the flag) as well as
                    // AutoFill; the tag index and browsing deliberately keep
                    // it, and recycle-bin state is never involved.
                    if resolvedAutoFillEnabled {
                        next.searchIndex.append(entry, tags: tags)
                    }
                    for tag in tags {
                        next.tagEntryIDs[tag, default: []].append(entry.id)
                    }
                } else {
                    next.recycleBinEntryIDs.insert(entry.id)
                }
            }

            for childGroup in group.groups {
                let childIncludedInSearch = includeInSearch && childGroup.id != recycleBinID
                // Paths start below the visible root, so neither the parser's
                // synthetic wrapper nor the database root's name shows up.
                let childFolderPath = childGroup.id == visibleRootID ? [] : folderPath + [FolderPathGroup(id: childGroup.id, name: childGroup.name)]
                totalEntryCount += index(
                    group: childGroup,
                    includeInSearch: childIncludedInSearch,
                    autoFillEnabled: resolvedAutoFillEnabled,
                    inheritedTags: accumulatedTags,
                    folderPath: childFolderPath
                )
            }

            next.groupEntryCounts[group.id] = totalEntryCount
            return totalEntryCount
        }

        index(group: root, includeInSearch: true, autoFillEnabled: true, inheritedTags: [], folderPath: [])
        return next
    }

    private func updateSearchResults() {
        searchResults = sortedEntries(entries(matching: searchText))
    }

    /// The main search's matching rules for a query of the caller's own, so the
    /// macOS menu bar quick search can search without moving the window's
    /// search field. Empty while locked, because the index is.
    func entries(matching rawQuery: String) -> [KPEntry] {
        _ = contentRevision
        return searchIndex.entries(matching: rawQuery)
    }

    private func synchronizeSelections() {
        workspace.reconcileSelection(
            visibleRootGroupID: workspaceRootGroupID,
            groupExists: { groupIndex[$0] != nil },
            tagExists: { tagEntryIDs[$0] != nil },
            entryIsSelectable: { entryIndex[$0] != nil && recycleBinEntryIDs.contains($0) == false }
        )
    }

    private static func nestedGroupCount(in group: KPGroup) -> Int {
        group.groups.reduce(0) { count, childGroup in
            count + 1 + nestedGroupCount(in: childGroup)
        }
    }

    private static func group(_ group: KPGroup, containsGroupID groupID: UUID) -> Bool {
        group.id == groupID || group.groups.contains { Self.group($0, containsGroupID: groupID) }
    }

    private static func groupIDs(in group: KPGroup) -> Set<UUID> {
        group.groups.reduce(into: [group.id]) { ids, childGroup in
            ids.formUnion(groupIDs(in: childGroup))
        }
    }

    /// Starts an unlock attempt and returns its token for `finishUnlockAttempt`.
    private func prepareForUnlock() -> UUID {
        activeCloudMergeContext?.revoke()
        keyCommitPublicationPermit?.close()
        keyCommitPublicationActionID = nil
        authenticatedLocalCiphertext = nil
        pendingBookmarkRead = nil
        let attempt = UUID()
        secretAccess.invalidate()
        activeUnlockAttempt = attempt
        unlockAttemptBackgroundedAt = nil
        // Adopt any heal the store performed since this session's reference
        // snapshot was taken (Documents-vault rebind, bookmark refresh,
        // filename re-derivation), so Try Again resolves the current stored
        // reference instead of failing on the stale one.
        refreshDatabaseReference()
        canRemoveMissingDocumentsFile = false
        sessionState = .unlocking
        draft = nil
        sessionKeyFileData = nil
        openTimeSHA512 = nil
        saveError = nil
        saveConflict = nil
        pendingLockRequest = nil
        unlockedMeta = nil
        binaryPool = nil
        visibleCloudSyncProgressID = nil
        cloudSyncProgress = nil
        unlockStatusMessage = databaseReference.isCloudBacked
            ? Self.syncStatusMessage(for: databaseReference)
            : Self.decryptingStatusMessage
        lastSharedCacheRefreshFingerprint = nil
        isRefreshingSharedCache = false
        lastSharedCacheRefreshAt = nil
        return attempt
    }

    /// Whether `attempt` may still set the unlock outcome, ending it if so.
    /// False once a lock or a locking background has ended it, or a newer
    /// attempt replaced it; the caller must then leave the state alone.
    private func finishUnlockAttempt(_ attempt: UUID) -> Bool {
        guard activeUnlockAttempt == attempt else { return false }
        activeUnlockAttempt = nil
        return true
    }

    /// `quickLaunchKey` is what Quick Launch stores: the composite key, or for
    /// a hardware-key database the pre-key, so the YubiKey response itself is
    /// never persisted.
    private func finalizeSuccessfulUnlock(
        payload: UnlockPayload,
        compositeKey: SymmetricKey,
        quickLaunchKey: SymmetricKey,
        usesHardwareKey: Bool,
        sessionKey: SymmetricKey,
        masterKeyEntered: Bool,
        localRead: PendingLocalSaveStore.ReadKeyPublication? = nil
    ) {
        prebuiltDerivedIndexes = payload.derivedIndexes.map { (payload.rootGroup, $0) }
        self.rootGroup = payload.rootGroup
        self.compositeKey = compositeKey
        self.masterKeyComposition = nil
        self.sessionUsesHardwareKey = usesHardwareKey
        self.sessionKey = sessionKey
        self.unlockedMeta = payload.meta
        self.openedFormatVersion = payload.formatVersion
        self.openTimeSHA512 = payload.openTimeSHA512
        if let innerHeader = payload.innerHeader {
            LocalDatabaseSaver.SessionHeaderStore.record(innerHeader, fileSHA512: payload.openTimeSHA512, databaseID: databaseReference.id)
        }
        authenticatedLocalCiphertext = databaseReference.isCloudBacked ? nil : payload.encryptedSnapshot
        if let localRead, localRead.lease.bookmarkRenewal != nil, let actionID = keyCommitPublicationActionID,
           localRead.sha512 == payload.openTimeSHA512, localRead.encryptedSnapshot == payload.encryptedSnapshot {
            pendingBookmarkRead = (localRead, actionID, lockCycleID)
        } else { pendingBookmarkRead = nil }
        self.binaryPool = payload.binaryPool
        self.draft = nil
        self.saveError = nil
        self.saveConflict = nil
        self.pendingLockRequest = nil
        self.lastLockCause = nil
        let followsFailedAttempt = failedAttempts > 0
        self.failedAttempts = 0
        self.lockoutUntil = nil
        self.sessionState = .unlocked
        synchronizeSelections()
        startInactivityTimer()
        if let backgroundedAt = unlockAttemptBackgroundedAt {
            // Opened while the app was in the background: hold the timer
            // until the return, as `handleSceneDidEnterBackground` does.
            unlockAttemptBackgroundedAt = nil
            backgroundEnteredAt = backgroundedAt
            cancelInactivityTimer(clearDeadline: false)
        } else {
            secretAccess.noteSuccessfulAuthentication()
        }

        quickUnlockItemHoldsSessionKey = false
        if !databaseReference.isCloudBacked, localRead == nil {
            DatabaseListStore.markDatabaseOpened(id: databaseReference.id, observed: databaseReference)
            refreshDatabaseReference()
        }
        refreshPendingUploadConflict()
        ReviewPromptService.noteSuccessfulUnlock(followsError: followsFailedAttempt)
    }

    /// `usedCachedExpressKey`: the stored express key opened this version,
    /// so a quick unlock may skip writing back the items it just read
    /// (`QuickUnlockKeychain.isRewriteRedundant`).
    private func publishReadKeys(
        _ read: PendingLocalSaveStore.ReadKeyPublication?, keys: QuickUnlockKeys,
        masterKeyEntered: Bool, usedCachedExpressKey: Bool = false, actionID: UUID, expectedCycle: Int
    ) async -> Bool {
        guard databaseReference.isCloudBacked || read != nil else { return true }
        let signpost = PerformanceSignpost.begin(.unlockKeychainPublish)
        defer { signpost.end() }
        guard expectedCycle == lockCycleID, keyCommitPublicationActionID == actionID,
              case .unlocked = sessionState else { return false }
        let reference = databaseReference
        keyCommitPublicationPermit?.close()
        let permit = DatabaseListStore.KeyCommitPublicationPermit(actionID: actionID, lockCycleID: expectedCycle)
        keyCommitPublicationPermit = permit
        defer { if keyCommitPublicationPermit === permit { keyCommitPublicationPermit = nil } }
        let effect = reference.isCloudBacked ? quickUnlockKeyPersistOperation : localReadKeyPersistOperation
        let authenticatedSHA = openTimeSHA512
        let io = localReadPublicationIO
        var stored = false
        // A bookmark renewal still has to be published under the fence.
        let rewriteIsRedundant = !masterKeyEntered && usedCachedExpressKey && read?.lease.bookmarkRenewal == nil
            && QuickUnlockKeychain.isRewriteRedundant(afterExpressUnlockOf: reference)
        do {
            if rewriteIsRedundant {
                stored = true
            } else {
                stored = try await CoordinatedFileReader.performBlocking(timeout: localReadPublicationTimeout,
                    onInterruption: { permit.close() }) {
                    defer { io.didFinish(); permit.finishWorker() }
                    let stored: Bool
                    if reference.isCloudBacked {
                        guard let sha = read?.sha512 ?? authenticatedSHA else { throw SaveError.saveContextUnavailable }
                        stored = try DatabaseListStore.withCloudKeyPublication(for: reference, sha512: sha, permit: permit, io: io) {
                            effect(keys, reference, masterKeyEntered)
                        }
                    } else {
                        guard let read else { throw SaveError.saveContextUnavailable }
                        stored = try DatabaseListStore.withLocalReadKeyPublication(for: reference, read: read, permit: permit, io: io) {
                            effect(keys, reference, masterKeyEntered)
                        }
                    }
                    if stored { _ = DatabaseListStore.clearLegacyKeychainFilename(for: read?.lease.bookmarkRenewal?.after ?? reference) }
                    return stored
                }
            }
        } catch {
            let interrupted = error is CoordinatedFileReader.TimeoutError || error is CancellationError
            localPublicationFailure(permit.state == .claimed ? "read-key-unconfirmed" : interrupted ? "read-key-interrupted" : "read-key", error)
            guard !interrupted, permit.state != .claimed, expectedCycle == lockCycleID,
                  keyCommitPublicationActionID == actionID, sessionState == .unlocked else {
                if read?.lease.bookmarkRenewal != nil, expectedCycle == lockCycleID,
                   keyCommitPublicationActionID == actionID, sessionState == .unlocked {
                    pendingUploadMergeFailure = .localSourceRecovery
                }
                return false
            }
            if let read, read.lease.bookmarkRenewal != nil {
                do {
                    let renewal = try await CoordinatedFileReader.performBlocking(timeout: localReadPublicationTimeout) {
                        try DatabaseListStore.authenticatedBookmarkRenewalForMerge(for: reference, read: read, io: io)
                    }
                    guard expectedCycle == lockCycleID, keyCommitPublicationActionID == actionID,
                          databaseReference == reference, case .unlocked = sessionState else { return false }
                    databaseReference.bookmarkData = renewal.after.bookmarkData
                    if pendingBookmarkRead?.actionID == actionID { pendingBookmarkRead = nil }
                } catch {
                    localPublicationFailure("read-bookmark-for-merge", error)
                    guard expectedCycle == lockCycleID, keyCommitPublicationActionID == actionID, sessionState == .unlocked else { return false }
                    pendingUploadMergeFailure = .localSourceRecovery
                    if !(error is CoordinatedFileReader.TimeoutError || error is CancellationError) {
                        _ = await recordDatabaseOpened(reference, actionID: actionID, expectedCycle: expectedCycle)
                    }
                    return false
                }
            }
            return await recordDatabaseOpened(reference, actionID: actionID, expectedCycle: expectedCycle)
        }
        guard expectedCycle == lockCycleID, keyCommitPublicationActionID == actionID,
              databaseReference == reference, case .unlocked = sessionState else { return false }
        if let renewal = read?.lease.bookmarkRenewal, reference == renewal.before {
            databaseReference.bookmarkData = renewal.after.bookmarkData
            if pendingBookmarkRead?.actionID == actionID { pendingBookmarkRead = nil }
        }
        quickUnlockItemHoldsSessionKey = stored && !sessionUsesHardwareKey
        guard await recordDatabaseOpened(reference, actionID: actionID, expectedCycle: expectedCycle) else { return false }
        if let rootGroup { populateCredentialStoreIfNeeded(root: rootGroup) }
        return true
    }

    /// Only after the publication worker has finished: a registry write during it invalidates the read it publishes against.
    private func recordDatabaseOpened(_ reference: DatabaseReference, actionID: UUID, expectedCycle: Int) async -> Bool {
        let opened = databaseReference
        let current = await Task.detached(priority: .userInitiated) {
            DatabaseListStore.markDatabaseOpened(id: reference.id, observed: opened)
            return DatabaseListStore.databases.first(where: { $0.id == reference.id })
        }.value
        guard expectedCycle == lockCycleID, keyCommitPublicationActionID == actionID, case .unlocked = sessionState else { return false }
        if databaseReference == opened, let current,
           PendingLocalSaveStore.PreferenceObservation(databaseReference).matches(current),
           databaseReference.hardwareKey == current.hardwareKey,
           current.cloudSyncMetadata?.keyEpoch == reference.cloudSyncMetadata?.keyEpoch {
            databaseReference = current
            // A revision published since the read is not the open tree's; saving under it would skip the conflict.
            databaseReference.updateCloudSyncMetadata {
                $0.remoteRev = opened.cloudSyncMetadata?.remoteRev
                $0.remoteContentHash = opened.cloudSyncMetadata?.remoteContentHash
                $0.remoteModifiedAt = opened.cloudSyncMetadata?.remoteModifiedAt
            }
        }
        return true
    }

    private func hardwareKeyCompositeKey(
        preKey: SymmetricKey,
        databaseData: Data,
        configuration: HardwareKeyConfiguration,
        attempt: UUID
    ) async throws -> SymmetricKey {
        let challenge = try await Task.detached(priority: .userInitiated) {
            try ChallengeResponseKey.challenge(forDatabase: databaseData)
        }.value
        guard activeUnlockAttempt == attempt else { throw HardwareKeyError.cancelled }

        unlockStatusMessage = String(localized: "Hold your YubiKey near the top of your device.")
        isAwaitingHardwareKey = true
        let operation = hardwareKeyResponseOperation
        let task = Task { @MainActor in try await operation(challenge, configuration) }
        hardwareKeyTask = task
        defer {
            // A lock can end this attempt while the key still holds its
            // answer; a newer attempt's request is not this one's to clear.
            if hardwareKeyTask == task {
                hardwareKeyTask = nil
                isAwaitingHardwareKey = false
            }
            if activeUnlockAttempt == attempt {
                unlockStatusMessage = Self.decryptingStatusMessage
            }
        }

        var response = try await task.value
        defer { SecureWipe.wipe(&response) }
        // A success already queued when Cancel was tapped must not unlock.
        guard task.isCancelled == false else { throw HardwareKeyError.cancelled }
        return ChallengeResponseKey.compositeKey(preKey: preKey, response: response)
    }

    private var hardwareKeyFailureContext: DatabaseOpenFailure.HardwareKeyContext {
        if databaseReference.hardwareKey != nil { return .configured }
        return availableHardwareKeyTransports.isEmpty ? .unavailable : .available
    }

    private func handleUnlockFailure(_ error: Error, diagnostics: DatabaseOpenDiagnostics?) {
        let failure = DatabaseOpenFailure.classify(
            error,
            isCloudBacked: databaseReference.isCloudBacked,
            hardwareKeyContext: hardwareKeyFailureContext,
            diagnostics: diagnostics
        )

        if failure.countsTowardFailedAttempts {
            failedAttempts += 1
            let delay = lockoutDelay
            if delay > 0 {
                lockoutUntil = Date.now.addingTimeInterval(delay)
                let seconds = Int(ceil(delay))
                canRemoveMissingDocumentsFile = false
                sessionState = .error(lockoutFailure(seconds: seconds, diagnostics: diagnostics))
                return
            }
        }

        canRemoveMissingDocumentsFile = evaluateMissingDocumentsFileRemoval(for: failure)
        sessionState = .error(failure)
    }

    private func lockoutFailure(seconds: Int, diagnostics: DatabaseOpenDiagnostics? = nil) -> DatabaseOpenFailure {
        DatabaseOpenFailure(
            title: String(localized: "Too Many Failed Attempts"),
            summary: String(localized: "KeeForge is temporarily slowing down unlock attempts. Try again in \(seconds) seconds."),
            technicalDetails: "Unlock temporarily rate-limited after repeated authentication failures.",
            errorCode: "auth.locked_out",
            category: .authentication,
            countsTowardFailedAttempts: false,
            canChooseDifferentFile: false,
            diagnostics: diagnostics
        )
    }

    private func reconcileOwnBookmarkBeforeMutation() async throws {
        guard let pending = pendingBookmarkRead else { return }
        let reference = databaseReference
        guard pending.cycle == lockCycleID, keyCommitPublicationActionID == pending.actionID,
              case .unlocked = sessionState, pending.read.lease.bookmarkRenewal?.before == reference,
              openTimeSHA512 == pending.read.sha512, authenticatedLocalCiphertext == pending.read.encryptedSnapshot,
              keyCommitPublicationPermit?.state != .claimed else { throw PendingLocalSaveStore.OwnershipError.recoveryRequired }
        keyCommitPublicationPermit?.close()
        let actionID = UUID()
        keyCommitPublicationActionID = actionID
        defer { if keyCommitPublicationActionID == actionID { keyCommitPublicationActionID = nil } }
        let io = localReadPublicationIO
        let renewal = try await CoordinatedFileReader.performBlocking(timeout: localReadPublicationTimeout) {
            try DatabaseListStore.authenticatedBookmarkRenewalForMerge(for: reference, read: pending.read, io: io)
        }
        guard pending.cycle == lockCycleID, keyCommitPublicationActionID == actionID,
              case .unlocked = sessionState, databaseReference == reference,
              openTimeSHA512 == pending.read.sha512, authenticatedLocalCiphertext == pending.read.encryptedSnapshot else {
            throw PendingLocalSaveStore.OwnershipError.sourceChanged
        }
        databaseReference.bookmarkData = renewal.after.bookmarkData
        pendingBookmarkRead = nil
    }

    /// A save replaces the file (a new inode), so a later list refresh renews the database bookmark.
    /// `reconcileReference` keeps the session's bookmark, so follow the renewal here, and only to the same file.
    @discardableResult
    private func adoptListBookmarkRenewalOfSameFile() async -> Bool {
        let reference = databaseReference
        guard !reference.isCloudBacked, pendingBookmarkRead == nil, let sessionBookmark = reference.bookmarkData else { return false }
        let cycle = lockCycleID
        let renewed = await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let current = DatabaseListStore.databases.first(where: { $0.id == reference.id }),
                  let listBookmark = current.bookmarkData, listBookmark != sessionBookmark else { return nil }
            var followed = reference
            followed.bookmarkData = listBookmark
            guard PendingLocalSaveStore.PreferenceObservation(followed).matches(current),
                  let sessionTarget = Self.bookmarkTarget(sessionBookmark),
                  let listTarget = Self.bookmarkTarget(listBookmark), sessionTarget == listTarget else { return nil }
            return listBookmark
        }.value
        guard let renewed, cycle == lockCycleID, databaseReference == reference, pendingBookmarkRead == nil else { return false }
        databaseReference.bookmarkData = renewed
        return true
    }

    /// Runs `read`, which compares the session's reference with the list's. A renewal of the same file can reach the
    /// list between the adoption and that comparison (the Mac settings sheet reads the file after every save), and is
    /// not a changed source: adopt it and compare again. Any other difference still throws.
    private func readFollowingListBookmarkRenewals<T: Sendable>(
        _ read: @escaping @Sendable (DatabaseReference) throws -> T
    ) async throws -> (reference: DatabaseReference, value: T) {
        let cycle = lockCycleID
        var retries = 3
        while true {
            let reference = databaseReference
            do {
                return (reference, try await Task.detached(priority: .userInitiated) { try read(reference) }.value)
            } catch PendingLocalSaveStore.OwnershipError.sourceChanged where retries > 0 {
                retries -= 1
                guard await adoptListBookmarkRenewalOfSameFile(), cycle == lockCycleID else {
                    throw PendingLocalSaveStore.OwnershipError.sourceChanged
                }
            }
        }
    }

    nonisolated private static func bookmarkTarget(_ bookmark: Data) -> PendingLocalSaveStore.TargetIdentity? {
        guard let url = SecurityScopedBookmarkManager.resolveURL(from: bookmark)?.url,
              !SecurityScopedBookmarkManager.isInTrashDirectory(url) else { return nil }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try? PendingLocalSaveStore.targetIdentity(at: url)
    }

    private func refreshSameEpochKeyFilePreference() async throws {
        await adoptListBookmarkRenewalOfSameFile()
        try await reconcileOwnBookmarkBeforeMutation()
        guard !databaseReference.isCloudBacked else { return }
        let cycle = lockCycleID
        let failure = localPublicationFailure
        let (reference, preference) = try await readFollowingListBookmarkRenewals {
            try DatabaseListStore.currentSameEpochPreference(for: $0, onFailure: failure)
        }
        guard cycle == lockCycleID, case .unlocked = sessionState,
              databaseReference.lastMasterKeyChangeAt == reference.lastMasterKeyChangeAt else { throw CancellationError() }
        databaseReference.keyFileBookmarkData = preference.bookmarkData
        databaseReference.keyFileFilename = preference.filename
    }

    func reconcileReference(_ reference: DatabaseReference) {
        guard reference.id == databaseReference.id else { return }
        // Session writes reach the list store before a delayed list callback can arrive.
        var current = DatabaseListStore.databases.first { $0.id == reference.id } ?? reference
        if sessionState == .unlocked || isSaving {
            let changedEpoch = current.lastMasterKeyChangeAt != databaseReference.lastMasterKeyChangeAt
                || current.cloudSyncMetadata?.keyEpoch != databaseReference.cloudSyncMetadata?.keyEpoch
            // A list refresh cannot authenticate a different target or master-key epoch.
            current.bookmarkData = databaseReference.bookmarkData
            current.source = databaseReference.source
            current.filename = databaseReference.filename
            current.isDocumentsResident = databaseReference.isDocumentsResident
            current.hasUnverifiedRelink = databaseReference.hasUnverifiedRelink
            current.hardwareKey = databaseReference.hardwareKey
            current.legacyKeychainFilename = databaseReference.legacyKeychainFilename
            if isSaving || changedEpoch {
                current.keyFileBookmarkData = databaseReference.keyFileBookmarkData
                current.keyFileFilename = databaseReference.keyFileFilename
            }
            current.lastMasterKeyChangeAt = databaseReference.lastMasterKeyChangeAt
        }
        if current != databaseReference {
            databaseReference = current
            if isReadOnly {
                workspace.endEntrySelection()
            }
        }
        // The upload drainer marks a conflict without touching the reference.
        refreshPendingUploadConflict()
    }

    private func refreshDatabaseReference() {
        if let refreshedReference = DatabaseListStore.databases.first(where: { $0.id == databaseReference.id }) {
            databaseReference = refreshedReference
        }
    }

    nonisolated private static func makeSharedCacheRefreshFingerprint(
        for reference: DatabaseReference
    ) throws -> SharedCacheRefreshFingerprint {
        if let metadata = reference.cloudSyncMetadata {
            return .cloud(
                fileID: metadata.fileId,
                remoteRev: metadata.remoteRev,
                remoteModifiedAt: metadata.remoteModifiedAt,
                lastSyncedAt: metadata.lastSyncedAt
            )
        }

        guard let url = DatabaseListStore.resolveDatabaseURL(for: reference, renewBookmark: false) else {
            throw SaveError.databaseLocationUnavailable
        }

        return .local(
            url: url,
            modificationDate: try readSecurityScopedModificationDate(from: url)
        )
    }

    /// The tags an entry contributes to the tag index and to its searchable
    /// text — its "effective tags": the entry's own tags first (source
    /// order), then every ancestor group's tags (root-most ancestor first),
    /// exact-string deduped keeping the first occurrence. The single seam
    /// both readers go through, so the index and search can never disagree
    /// about an entry's tags. Slice 04's suggestion exclusions consume this
    /// same own-first ordering.
    nonisolated private static func effectiveTags(for entry: KPEntry, inheritedGroupTags: [String]) -> [String] {
        TagNormalizer.tags(from: entry.tags + inheritedGroupTags)
    }

    private func makeWorkingDraft() throws -> DatabaseDraft {
        if let draft {
            return draft
        }
        // An edit staged now could not be saved, and it would keep the key check from closing the database.
        guard cloudKeyCheck.isPending == false else { throw SaveError.databaseIsReadOnly }

        guard let rootGroup = rootGroup,
              let unlockedMeta,
              let sessionKey else {
            throw SaveError.saveContextUnavailable
        }

        return DatabaseDraft(
            rootGroup: rootGroup,
            meta: unlockedMeta,
            sessionKey: sessionKey,
            binaryPoolFields: binaryPool?.rawFields
        )
    }

    private func makeUnlockDiagnostics(
        unlockMethod: DatabaseOpenDiagnostics.UnlockMethod,
        passwordSupplied: Bool,
        keyFileSupplied: Bool,
        failedAttemptsBeforeAttempt: Int,
        encryptedData: Data?,
        cloudSyncStatus: CloudSyncResolution.Status?
    ) -> DatabaseOpenDiagnostics {
        DatabaseOpenDiagnostics.make(
            reference: databaseReference,
            unlockMethod: unlockMethod,
            passwordSupplied: passwordSupplied,
            keyFileSupplied: keyFileSupplied,
            failedAttemptsBeforeAttempt: failedAttemptsBeforeAttempt,
            encryptedData: encryptedData,
            cloudSyncStatus: cloudSyncStatus
        )
    }

    /// Contacts the provider without touching session state, so a caller can
    /// start it early and drop the result. nil for a local database.
    /// Its progress shows only once `visibleCloudSyncProgressID` is set to
    /// `progressID`.
    private func prefetchCloudCopyForOpen(progressID: UUID) async throws -> CloudSyncResolution? {
        guard databaseReference.isCloudBacked else { return nil }
        return try await syncCloudCopyForOpen(progressID: progressID)
    }

    private func syncCloudCopyForOpen(progressID: UUID) async throws -> CloudSyncResolution {
        try await cloudSyncOperation(databaseReference) { progress in
            Task { @MainActor in
                guard self.visibleCloudSyncProgressID == progressID else { return }
                self.cloudSyncProgress = progress
            }
        }
    }

    private func syncCloudCopyForOpenShowingProgress() async throws -> CloudSyncResolution {
        let progressID = UUID()
        visibleCloudSyncProgressID = progressID
        return try await syncCloudCopyForOpen(progressID: progressID)
    }

    /// A cloud read's registry write, started before the parse and joined
    /// after it by `applyCloudReadReference`.
    private struct PendingCloudReadReference {
        let task: Task<DatabaseReference, Never>
        let observed: DatabaseReference
        let cycle: Int
    }

    /// Bytes read for one file and key never open under another: a lock, a
    /// change of either or a local save since the read cancels the attempt. The list may
    /// refresh anything else meanwhile, but the sync metadata stays the
    /// read's, so a newer revision is never paired with these bytes.
    private func applyCloudReadReference(_ pending: PendingCloudReadReference?) async throws {
        guard let pending else { return }
        let reference = await pending.task.value
        guard pending.cycle == lockCycleID,
              Self.opensSameCloudFile(databaseReference, as: pending.observed) else { throw CancellationError() }
        databaseReference.source = reference.source
    }

    nonisolated private static func opensSameCloudFile(_ current: DatabaseReference, as observed: DatabaseReference) -> Bool {
        PendingLocalSaveStore.PreferenceObservation(observed).matches(current)
            && observed.hardwareKey == current.hardwareKey
            && observed.cloudSyncMetadata?.keyEpoch == current.cloudSyncMetadata?.keyEpoch
            && observed.cloudSyncMetadata?.localHeadOperationID == current.cloudSyncMetadata?.localHeadOperationID
    }

    nonisolated private static func publishCloudReadMetadata(
        _ resolution: CloudSyncResolution, observed: DatabaseReference, io: DurableFileWriteIO
    ) -> DatabaseReference? {
        guard resolution.pendingUploadSources.isEmpty, resolution.reference.id == observed.id,
              let baseline = observed.cloudSyncMetadata,
              let learned = resolution.reference.cloudSyncMetadata else { return nil }
        let update = DatabaseListStore.compareAndUpdateCloudSyncMetadata(for: observed.id, ifUnchangedFrom: baseline, observedReference: observed, io: io) {
            $0.remoteContentHash = learned.remoteContentHash
            $0.remoteModifiedAt = learned.remoteModifiedAt
            $0.remoteRev = learned.remoteRev
            $0.lastSyncedAt = learned.lastSyncedAt
            $0.lastSyncIssue = learned.lastSyncIssue
        }
        switch update {
        case .published:
            var reference = observed
            reference.updateCloudSyncMetadata {
                $0.remoteContentHash = learned.remoteContentHash
                $0.remoteModifiedAt = learned.remoteModifiedAt
                $0.remoteRev = learned.remoteRev
                $0.lastSyncedAt = learned.lastSyncedAt
                $0.lastSyncIssue = learned.lastSyncIssue
            }
            return reference
        case .mismatch, .removed, .writeFailed, .visibleUnconfirmed:
            // Bytes already read cannot borrow a newer reference's authority after a rejected CAS.
            return nil
        }
    }

    private func readDatabaseData(
        attempt: UUID,
        prefetchedCloudResolution: CloudSyncResolution? = nil
    ) async throws -> (url: URL, data: Data, cloudSyncStatus: CloudSyncResolution.Status?, cacheLease: PendingLocalSaveStore.CacheReadLease?, readProof: PendingLocalSaveStore.ReadKeyPublication?, sha512: Data?, cloudReference: PendingCloudReadReference?) {
        let signpost = PerformanceSignpost.begin(.unlockFileRead)
        defer { signpost.end() }
        if databaseReference.isCloudBacked {
            let observedReference = databaseReference
            let observedCycle = lockCycleID
            let resolution = if let prefetchedCloudResolution {
                prefetchedCloudResolution
            } else {
                try await syncCloudCopyForOpenShowingProgress()
            }
            guard observedCycle == lockCycleID,
                  Self.opensSameCloudFile(databaseReference, as: observedReference) else { throw CancellationError() }
            guard activeUnlockAttempt == attempt else { throw CancellationError() }
            visibleCloudSyncProgressID = nil
            cloudSyncProgress = nil
            cloudSyncBannerText = resolution.bannerMessage
            resetCloudSyncStatus()
            isCloudRefreshPending = resolution.status == .refreshSkipped
            openingSyncReachedCloud = Self.reachedCloud(resolution.status)
            hasPendingCloudUploads = pendingUploadMarkerCheck(resolution.reference)
            unlockStatusMessage = Self.decryptingStatusMessage
            // The registry write needs no key, so it overlaps the KDF and parse.
            let readReference = Task.detached(priority: .userInitiated) { [cloudMetadataWriteIO] in
                Self.publishCloudReadMetadata(resolution, observed: observedReference, io: cloudMetadataWriteIO) ?? observedReference
            }
            return (resolution.localURL, resolution.data, resolution.status, nil, nil, nil,
                    PendingCloudReadReference(task: readReference, observed: observedReference, cycle: observedCycle))
        }

        cloudSyncBannerText = nil
        unlockStatusMessage = Self.decryptingStatusMessage

        let reference = databaseReference
        var lease = await Task.detached { try? PendingLocalSaveStore.captureCacheReadLease(for: reference) }.value
        let result = try await localDatabaseReadOperation(reference)
        guard activeUnlockAttempt == attempt else { throw CancellationError() }
        lease?.bookmarkRenewal = result.bookmarkRenewal
        let sha = await Task.detached { FileDigest.sha512(result.data) }.value
        let proof: PendingLocalSaveStore.ReadKeyPublication?
        if let lease, let target = result.sourceIdentity {
            proof = .init(lease: lease, target: target, sha512: sha, sharedCopy: reference.bookmarkData == nil, encryptedSnapshot: result.data)
        } else { proof = nil }
        return (result.url, result.data, nil, lease, proof, sha, nil)
    }

    nonisolated static func readLocalDatabase(
        reference: DatabaseReference,
        resolveBookmark: @escaping @Sendable (Data) -> (url: URL, isStale: Bool)? = SecurityScopedBookmarkManager.resolveURL,
        bookmarkRenewalIO: DurableFileWriteIO = .init()
    ) async throws -> LocalDatabaseReadResult {
        try await CoordinatedFileReader.performBlocking(timeout: localDatabaseReadTimeout) {
            var renewal: DatabaseListStore.DatabaseBookmarkRenewal?
            guard let location = DatabaseListStore.locateDatabaseFile(for: reference, resolveBookmark: resolveBookmark,
                bookmarkRenewalIO: bookmarkRenewalIO, onBookmarkRenewal: { renewal = $0 }) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            guard case .available(let url) = location else {
                throw DatabaseListStore.LocalDatabaseFileError.databaseInTrash
            }

            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer {
                if hasSecurityScope {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            var error: NSError?
            var result: Result<LocalDatabaseReadResult, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { source in
                result = Result { LocalDatabaseReadResult(url: source, data: try Data(contentsOf: source),
                    sourceIdentity: try PendingLocalSaveStore.targetIdentity(at: source), bookmarkRenewal: renewal) }
            }
            if let error { throw error }
            guard let result else { throw CocoaError(.fileReadUnknown) }
            return try result.get()
        }
    }

    /// Returns whether it published (or found the identical set already
    /// published). The entry walk and identity build run in the manager's
    /// queue, off the main actor.
    ///
    /// `skippingUnchangedPublication` is for in-session refreshes (an edit
    /// staged, discarded, saved, merged or reloaded): the manager leaves the
    /// store alone when it already holds exactly this identity set from this
    /// process and nothing has written to it since. It applies only while the
    /// active pointer already named this database, so a refresh that takes
    /// the pointer over always writes. An unlock or an explicit refresh never
    /// skips.
    @discardableResult
    private func populateCredentialStoreIfNeeded(root: KPGroup, skippingUnchangedPublication: Bool = false) -> Bool {
        guard Self.permitsPublishingIdentities(for: databaseReference, openTimeSHA512: openTimeSHA512) else { return false }
        let pointerAlreadyNamedDatabase = DatabaseListStore.activeAutoFillDatabaseID == databaseReference.id
        DatabaseListStore.activeAutoFillDatabaseID = databaseReference.id
        let signpost = PerformanceSignpost.begin(.credentialStoreRefresh)
        defer { signpost.end() }
        CredentialIdentityStoreManager.populate(
            fromTree: root,
            entries: { DatabaseViewModel.credentialStoreEntries(from: $0) },
            for: databaseReference.id,
            skippingUnchangedPublication: skippingUnchangedPublication && pointerAlreadyNamedDatabase
        )
        credentialStoreShowsDraft = false
        return true
    }

    /// Blocks on the owner lock for a local database and decodes the registry,
    /// so a lock calls it only off the main actor.
    nonisolated private static func permitsPublishingIdentities(
        for reference: DatabaseReference, openTimeSHA512: Data?
    ) -> Bool {
        guard SettingsService.quickAutoFillEnabled else { return false }
        if !reference.isCloudBacked {
            guard let openTimeSHA512,
                  PendingLocalSaveStore.permitsPublishingReadCopy(sha512: openTimeSHA512, for: reference.id) else { return false }
        }
        // Check the persisted registry (not just the in-memory copy, which can
        // be stale after the list screen toggles the flag): a database with
        // AutoFill disabled must neither claim the active pointer nor publish
        // identities — whatever database last populated the credential store
        // keeps its suggestions untouched.
        let currentReference = DatabaseListStore.databases.first { $0.id == reference.id } ?? reference
        return currentReference.autoFillEnabled
    }

    /// A lock that drops a draft the credential store shows (a staged edit is
    /// published at once) puts the saved tree's identities back, as
    /// `discardDraft()` does, but checks the gates off the main actor, never
    /// claims the active pointer, and publishes only while this session is
    /// still locked in the cycle the lock starts (a later unlock republishes
    /// by itself). An incremental store refreshes this database's identities
    /// whoever owns the pointer; a whole-store write happens only while the
    /// pointer still names this database (decided in the manager's queue).
    ///
    /// The task holds the view model strongly: a Mac window closed with
    /// Don't Save releases its session right after the lock, and by then the
    /// view model holds no secrets.
    private func republishSavedIdentitiesReplacingDraft() {
        guard credentialStoreShowsDraft else { return }
        credentialStoreShowsDraft = false
        guard let root = rootGroup else { return }
        let reference = databaseReference
        let sha = openTimeSHA512
        let lockedCycle = lockCycleID + 1
        Task.detached(priority: .utility) {
            guard Self.permitsPublishingIdentities(for: reference, openTimeSHA512: sha) else { return }
            await MainActor.run {
                guard self.lockCycleID == lockedCycle, self.sessionState == .locked else { return }
                CredentialIdentityStoreManager.populate(
                    fromTree: root, entries: { DatabaseViewModel.credentialStoreEntries(from: $0) },
                    for: reference.id, onlyWhileActiveWithoutIncrementalUpdates: true
                )
            }
        }
    }

    /// Refreshes the shared AutoFill cache after an unlock read — local
    /// databases only. Cloud-backed unlocks read `data` FROM that cache, so
    /// rewriting it is redundant and unsafe: an AutoFill save landing between
    /// the coordinator's read and this write would be reverted with no backup,
    /// since only the coordinator's paths honor the pending-marker gate. Local
    /// databases never have markers, so the plain rewrite is safe there.
    ///
    /// A pending local save is the exception: the shared copy holds an
    /// AutoFill save the file does not, and replacing it would hide that save
    /// from AutoFill until it is merged. `mergePendingLocalSaves` refreshes it
    /// once the file holds the save.
    ///
    /// It needs no key, so it runs alongside the KDF and parse. The unlock
    /// joins it before publishing read keys or merging pending saves, and
    /// before reporting a failure, so no publication outlives the attempt.
    private func startLocalCachePublication(
        _ data: Data, sha512: Data?, lease: PendingLocalSaveStore.CacheReadLease?
    ) -> Task<Void, Never>? {
        guard !databaseReference.isCloudBacked, let lease else { return nil }
        let reference = databaseReference
        let failure = localPublicationFailure
        return Task.detached(priority: .userInitiated) {
            let signpost = PerformanceSignpost.begin(.unlockCachePublish)
            defer { signpost.end() }
            _ = try? LocalDatabaseSaver.cacheLocalSnapshot(data, for: reference, lease: lease, sha512: sha512,
                onFailure: { stage, error in failure("read-cache-" + stage.rawValue, error) })
        }
    }

    private func refreshCredentialStoreIfStillUnlocked(with root: KPGroup, expectedLockCycleID: Int) {
        guard expectedLockCycleID == lockCycleID else { return }
        guard case .unlocked = sessionState else { return }
        populateCredentialStoreIfNeeded(root: root)
    }

    private func refreshCredentialStoreForCurrentTreeIfNeeded() {
        guard case .unlocked = sessionState else { return }
        guard let currentRootGroup else { return }
        if populateCredentialStoreIfNeeded(root: currentRootGroup, skippingUnchangedPublication: true) {
            credentialStoreShowsDraft = draft != nil
        }
    }

    func conflictCopyFilename(for filename: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        // Seconds, not minutes: two conflict resolutions a few seconds apart
        // otherwise produce the same name, and the second copy would land on
        // the first — destroying the exact bytes this feature exists to keep.
        formatter.dateFormat = "yyyy-MM-dd HHmmss"

        let stem = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        let suffix = " (conflict \(formatter.string(from: conflictCopyDateProvider())))"
        if ext.isEmpty {
            return stem + suffix
        }
        return "\(stem)\(suffix).\(ext)"
    }

    private static func findGroup(_ groupID: UUID, in rootGroup: KPGroup?) -> KPGroup? {
        guard let rootGroup else { return nil }
        if rootGroup.id == groupID {
            return rootGroup
        }

        for childGroup in rootGroup.groups {
            if let match = findGroup(groupID, in: childGroup) {
                return match
            }
        }

        return nil
    }

    static func encryptConflictCopy(
        draft: DatabaseDraft,
        compositeKey: SymmetricKey,
        sourceData: Data
    ) async throws -> Data {
        try await Task.detached(priority: .utility) {
            let parsed = try KDBXParser.parse(
                data: sourceData,
                compositeKey: compositeKey,
                sessionKey: SymmetricKey(size: .bits256),
                kdfPolicy: .mainApp
            )
            return try draft.write(compositeKey: compositeKey, header: parsed.header, kdfPolicy: .mainApp)
        }.value
    }

    private static func writeConflictCopyLocally(
        reference: DatabaseReference,
        filename: String,
        bytes: Data
    ) async throws {
        try await Task.detached(priority: .utility) {
            let originalURL: URL
            let usesSecurityScope: Bool
            if reference.bookmarkData == nil {
                // App-only databases live in the shared cache; the conflict
                // copy lands next to it, where the database itself is read.
                originalURL = DatabaseListStore.cacheLocation(for: reference)
                usesSecurityScope = false
            } else {
                // A bookmarked database must resolve to a usable file — the
                // cache directory is not user-visible, so writing the copy
                // there would silently strand it. Failing keeps the draft
                // alive for the user to retry.
                guard let location = DatabaseListStore.locateDatabaseFile(for: reference) else {
                    throw SaveError.databaseLocationUnavailable
                }
                guard case .available(let url) = location else {
                    throw DatabaseListStore.LocalDatabaseFileError.databaseInTrash
                }
                originalURL = url
                usesSecurityScope = true
            }
            let hasSecurityScope = usesSecurityScope ? originalURL.startAccessingSecurityScopedResource() : false
            defer {
                if hasSecurityScope {
                    originalURL.stopAccessingSecurityScopedResource()
                }
            }

            let destinationURL = Self.availableConflictCopyURL(
                in: originalURL.deletingLastPathComponent(),
                filename: filename
            )
            try CoordinatedFileReader.writeData(
                bytes,
                to: destinationURL,
                options: .atomicProtected
            )
        }.value
    }

    /// A cloud conflict copy retains its own creation record without registering a database.
    static func writeConflictCopyToCloud(
        reference: DatabaseReference,
        fileID: String,
        bytes: Data,
        batchID: UUID? = nil,
        providerResolver: (String) -> CloudProvider? = CloudProviderRegistry.provider(for:),
        creationEnvironment: CloudFileCreationCoordinator.Environment = .live
    ) async throws {
        guard let metadata = reference.cloudSyncMetadata else { throw SaveError.saveContextUnavailable }
        guard let provider = providerResolver(metadata.provider) else { throw CloudProviderError.notAuthenticated }
        let template = DatabaseReference(id: UUID(), nickname: reference.nickname,
            filename: (fileID as NSString).lastPathComponent, bookmarkData: nil,
            keyFileBookmarkData: reference.keyFileBookmarkData, keyFileFilename: reference.keyFileFilename,
            isQuickLaunch: false, lastOpenedAt: nil, addedAt: .now, colorTag: reference.colorTag,
            legacyKeychainFilename: nil, isReadOnly: reference.isReadOnly, hardwareKey: reference.hardwareKey)
        var environment = creationEnvironment
        environment.createFile = { _, accountID, path, bytes in
            try await provider.createFile(accountId: accountID, path: path, data: bytes, progress: { _ in })
        }
        _ = try await CloudFileCreationCoordinator.create(operationID: UUID(), provider: metadata.provider,
            accountID: metadata.accountId, target: fileID, bytes: bytes, referenceTemplate: template,
            isConflictCopy: true, conflictBatchID: batchID, environment: environment)
    }

    /// How many numbered names a conflict copy may try before giving up.
    /// Reaching it needs 20 copies of one database within a single second.
    nonisolated private static let conflictCopyNameAttemptLimit = 20

    /// Inserts ` <attempt>` ahead of the extension (`… 143012).kdbx` becomes
    /// `… 143012) 2.kdbx`). Works on a bare filename or a full provider path.
    nonisolated private static func uniquifiedConflictCopyName(_ name: String, attempt: Int) -> String {
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        let numberedStem = "\(stem) \(attempt)"
        return ext.isEmpty ? numberedStem : "\(numberedStem).\(ext)"
    }

    /// Picks a free name for a local conflict copy. Same no-overwrite rule as
    /// the cloud path, expressed as a search because
    /// `CoordinatedFileReader.writeData` replaces whatever is there. The
    /// check-then-write window is inherent without `O_EXCL`.
    nonisolated private static func availableConflictCopyURL(in directory: URL, filename: String) -> URL {
        let fileManager = FileManager.default
        let preferredURL = directory.appendingPathComponent(filename)
        guard fileManager.fileExists(atPath: preferredURL.path) else {
            return preferredURL
        }

        var lastCandidate = preferredURL
        for attempt in 2...conflictCopyNameAttemptLimit {
            lastCandidate = directory.appendingPathComponent(
                uniquifiedConflictCopyName(filename, attempt: attempt)
            )
            if fileManager.fileExists(atPath: lastCandidate.path) == false {
                return lastCandidate
            }
        }
        return lastCandidate
    }

    private static func siblingCloudConflictFileID(currentFileID: String, filename: String) -> String {
        let currentURL = URL(fileURLWithPath: currentFileID)
        let directory = currentURL.deletingLastPathComponent()
        let siblingURL = directory.appendingPathComponent(filename)
        let siblingPath = siblingURL.path
        return siblingPath.hasPrefix("/") ? siblingPath : "/\(siblingPath)"
    }

    static func reloadDatabase(reference: DatabaseReference, compositeKey: SymmetricKey) async throws -> ReloadedDatabase {
        try await reloadDatabase(reference: reference, compositeKey: compositeKey, providerResolver: CloudProviderRegistry.provider(for:))
    }

    static func reloadDatabase(
        reference: DatabaseReference,
        compositeKey: SymmetricKey,
        providerResolver: @Sendable (String) -> CloudProvider?
    ) async throws -> ReloadedDatabase {
        let data: Data
        let updatedReference: DatabaseReference
        var cloudSyncStatus: CloudSyncResolution.Status?

        if reference.isCloudBacked {
            // An explicit reload (after a save conflict) has to see the
            // remote copy, or a manual-policy database reloads its stale
            // cache and conflicts again.
            let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                honorsManualSyncPolicy: false,
                providerResolver: providerResolver
            )
            if !resolution.pendingUploadSources.isEmpty { throw CloudPendingMergeRequired(remoteData: resolution.data) }
            data = resolution.data
            updatedReference = resolution.reference
            cloudSyncStatus = resolution.status
        } else {
            guard let location = DatabaseListStore.locateDatabaseFile(for: reference, renewBookmark: false) else {
                throw SaveError.databaseLocationUnavailable
            }
            guard case .available(let url) = location else {
                throw DatabaseListStore.LocalDatabaseFileError.databaseInTrash
            }
            data = try readSecurityScopedData(from: url)
            updatedReference = reference
        }

        return try await parseReloadedDatabase(
            data: data,
            reference: updatedReference,
            compositeKey: compositeKey,
            cloudSyncStatus: cloudSyncStatus
        )
    }

    nonisolated private static func parseReloadedDatabase(
        data: Data,
        reference: DatabaseReference,
        compositeKey: SymmetricKey,
        cloudSyncStatus: CloudSyncResolution.Status?
    ) async throws -> ReloadedDatabase {
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try await Task.detached(priority: .utility) {
            try KDBXParser.parse(
                data: data,
                compositeKey: compositeKey,
                sessionKey: sessionKey,
                kdfPolicy: .mainApp
            )
        }.value

        return ReloadedDatabase(
            reference: reference,
            rootGroup: parsed.rootGroup,
            meta: parsed.meta,
            formatVersion: parsed.header.formatVersion,
            sessionKey: sessionKey,
            openTimeSHA512: FileDigest.sha512(data),
            binaryPool: BinaryPool(rawFields: parsed.header.innerHeaderBinaryFields),
            cloudSyncStatus: cloudSyncStatus, encryptedSnapshot: reference.isCloudBacked ? nil : data
        )
    }

    nonisolated private static func readSecurityScopedData(from url: URL) throws -> Data {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try CoordinatedFileReader.readData(from: url)
    }

    nonisolated private static func readSecurityScopedModificationDate(from url: URL) throws -> Date? {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
