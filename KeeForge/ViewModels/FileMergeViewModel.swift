import Foundation
import KDBXKit

/// State for Merge from File on iPhone, iPad and Mac. Reading, merging and
/// saving live in `DatabaseViewModel`; this holds what one visit needs and
/// drops it when the screen closes or the database locks.
@MainActor @Observable
final class FileMergeViewModel {
    typealias FileReader = @Sendable (_ url: URL, _ maximumByteCount: Int?) async throws -> Data

    enum Activity: Equatable { case reading, merging }

    private(set) var fileName: String?
    private(set) var activity: Activity?
    /// The session's own key does not open the file.
    private(set) var needsKey = false
    private(set) var keyFileName: String?
    private(set) var changes: DatabaseFileMerge.Changes?
    private(set) var outcome: FileMergeOutcome?
    private(set) var errorMessage: String?
    var password = ""

    private let session: DatabaseViewModel
    private let readFile: FileReader
    private var fileData: Data?
    /// Zeroed when its last holder lets go, which can be a parse still running.
    private var keyFileData: Data?
    private var proposal: FileMergeProposal?
    /// Changes whenever a result still on its way no longer belongs to this visit.
    private var requestID = 0

    init(session: DatabaseViewModel, readFile: @escaping FileReader = FileMergeViewModel.readInPlace) {
        self.session = session
        self.readFile = readFile
    }

    var canUseKey: Bool {
        needsKey && activity == nil && (!password.isEmpty || keyFileData != nil)
    }

    var canMerge: Bool {
        activity == nil && outcome == nil && !session.isReadOnly && changes?.isEmpty == false
    }

    func loadFile(at url: URL) async {
        guard activity != .merging else { return }
        discard()
        let request = requestID
        activity = .reading
        do {
            let data = try await readFile(url, KDBXContainer.maxDecompressedPayloadSize)
            guard request == requestID else { return }
            fileData = data
            fileName = url.lastPathComponent
            try await prepare(key: nil, request: request)
        } catch {
            finish(with: error, request: request)
        }
    }

    func selectKeyFile(at url: URL) async {
        guard needsKey, activity == nil else { return }
        let request = requestID
        do {
            var data = try await readFile(url, nil)
            defer { SecureWipe.wipe(&data) }
            guard request == requestID else { return }
            keyFileData = SecureWipe.wipingData(copying: data)
            keyFileName = url.lastPathComponent
            errorMessage = nil
        } catch {
            guard request == requestID else { return }
            errorMessage = String(localized: "The key file could not be read.")
        }
    }

    func clearKeyFile() {
        keyFileData = nil
        keyFileName = nil
    }

    func openWithKey() async {
        guard canUseKey else { return }
        let request = requestID
        activity = .reading
        errorMessage = nil
        do {
            try await prepare(key: FileMergeKey(password: password, keyFileData: keyFileData), request: request)
        } catch {
            finish(with: error, request: request)
        }
    }

    func merge() async {
        guard canMerge, let proposal else { return }
        let request = requestID
        activity = .merging
        errorMessage = nil
        do {
            let outcome = try await session.saveFileMerge(proposal)
            guard request == requestID else { return }
            discardFile()
            self.outcome = outcome
            activity = nil
        } catch {
            finish(with: error, request: request)
        }
    }

    /// Drops the file, its contents and its key.
    func discard() {
        requestID += 1
        activity = nil
        errorMessage = nil
        outcome = nil
        fileName = nil
        discardFile()
    }

    private func prepare(key: FileMergeKey?, request: Int) async throws {
        guard let fileData else { return }
        let prepared = try await session.prepareFileMerge(data: fileData, key: key)
        guard request == requestID else { return }
        discardFile()
        proposal = prepared
        changes = prepared.changes
        activity = nil
    }

    private func finish(with error: Error, request: Int) {
        guard request == requestID else { return }
        activity = nil
        switch error {
        case FileMergeFailure.wrongKey, FileMergeFailure.keyFileUnreadable:
            // The first attempt uses the session's key, so failing it is no mistake to report.
            errorMessage = needsKey ? Self.message(for: error) : nil
            needsKey = true
            return
        default:
            break
        }
        errorMessage = Self.message(for: error)
        // A save that failed can be tried again; any other failure needs the file picked anew.
        guard proposal == nil || error is FileMergeFailure else { return }
        discardFile()
        fileName = nil
    }

    private func discardFile() {
        fileData = nil
        proposal = nil
        changes = nil
        needsKey = false
        password = ""
        clearKeyFile()
    }

    static var unfinishedChangesMessage: String {
        String(localized: "Save your changes and resolve any save conflict before you merge.")
    }

    private static func message(for error: Error) -> String {
        switch error {
        case DatabaseFileMerge.Failure.differentDatabase:
            String(localized: "This file is a different database. You can merge only another copy of this database.")
        case DatabaseFileMerge.Failure.attachmentDataMissing:
            String(localized: "One of the copies is missing the data of an attachment, so merging them could show the wrong file for it. Nothing was merged.")
        case DatabaseFileMerge.Failure.attachmentsTooLarge:
            String(localized: "With the attachments of both copies, the database would be too large for KeeForge to open again. Nothing was merged.")
        case FileMergeFailure.wrongKey:
            String(localized: "The password or key file didn’t open this file. A file that also needs a YubiKey can’t be merged.")
        case FileMergeFailure.keyFileUnreadable:
            String(localized: "The key file could not be read.")
        case FileMergeFailure.unreadable:
            String(localized: "KeeForge couldn’t read this file. It may be damaged, or not a KeePass database.")
        case FileMergeFailure.legacyFormat:
            String(localized: "This file uses the older KDBX 3.1 format, which KeeForge can’t merge. Save it as KDBX 4 in another KeePass app first.")
        case FileMergeFailure.unfinishedChanges:
            unfinishedChangesMessage
        case FileMergeFailure.databaseChanged:
            String(localized: "This database changed while you were reviewing the merge. Choose the file again.")
        case FileMergeFailure.fileChanged:
            String(localized: "This database changed outside KeeForge, so nothing was merged. Lock and unlock it to load the latest version, then merge again.")
        case FileMergeFailure.sessionUnavailable, is CancellationError:
            String(localized: "Unlock the database to merge a file.")
        case CocoaError.fileReadTooLarge:
            String(localized: "This file is too large for KeeForge to merge.")
        default:
            error.localizedDescription
        }
    }

    /// Reads the picked file where it is, so no copy is left behind.
    nonisolated static func readInPlace(_ url: URL, maximumByteCount: Int?) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }
            return try CoordinatedFileReader.readData(from: url, maximumByteCount: maximumByteCount)
        }.value
    }
}

extension DatabaseFileMerge.Change {
    var displayTitle: String {
        if !title.isEmpty { return title }
        return kind == .entry ? String(localized: "(untitled)") : String(localized: "Group")
    }
}
