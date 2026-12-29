import CryptoKit
import Foundation
import KDBXKit

/// An open database's way out of a master-key change whose upload was never confirmed (`CloudKeyChangeCheck`).
/// The session owns it and refreshes it with its other pending-upload state.
@MainActor @Observable
final class CloudKeyCheckViewModel {
    enum Prompt: Equatable {
        case changed
        case notChanged
        case confirmKeepingOldKey
        case otherKey
        case confirmStartingAgain
        case checkFailed
        case failed(String)
    }

    struct Environment {
        var saver: CloudDatabaseSaver.Environment = .live
        var reference: @MainActor (UUID) -> DatabaseReference? = { id in DatabaseListStore.databases.first { $0.id == id } }
        /// Replaces the copy on this device with the cloud's.
        var sync: @Sendable (DatabaseReference) async throws -> Void = { reference in
            _ = try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, honorsManualSyncPolicy: false,
                                                                   allowCachedFallback: false)
        }
        /// An alert cannot appear while another alert or a sheet is still closing.
        var betweenPrompts: Duration = .milliseconds(500)
    }

    var prompt: Prompt?
    var asksForNewKey = false
    var newPassword = "" { didSet { if newPassword != oldValue { keyError = nil } } }
    private(set) var keyFileName: String?
    private(set) var keyError: String?
    private(set) var isPending = false
    private(set) var isWorking = false

    private let databaseID: UUID
    private weak var session: DatabaseViewModel?
    private let environment: Environment
    private var change: PendingUploadQueue.StoredMarker?
    private var copy: CloudKeyChangeCheck.CloudCopy?
    private var keyFileData: Data?
    private var rejectedKeys = 0

    init(databaseID: UUID, session: DatabaseViewModel?, environment: Environment = .init()) {
        self.databaseID = databaseID
        self.session = session
        self.environment = environment
    }

    /// Settling the change locks the session, which would drop unsaved edits.
    var hasUnsavedChanges: Bool { session.map { $0.isDirty || $0.hasUnsavedEditor } ?? false }
    var canCheck: Bool { !isWorking && !hasUnsavedChanges && session?.isSaving != true }
    var canCheckNewKey: Bool { !isWorking && (!newPassword.isEmpty || keyFileData != nil) }

    var noticeText: String {
        let text = String(localized: "KeeForge couldn’t confirm that the new master key reached the cloud. Until you check, keep both keys. You can’t save or sync this database.")
        guard hasUnsavedChanges else { return text }
        return text + " " + String(localized: "Discard your unsaved changes before you check the cloud copy.")
    }

    func refresh() {
        change = CloudKeyChangeCheck.pendingChange(for: databaseID, queue: environment.saver.queue)
        if isPending != (change != nil) { isPending = change != nil }
    }

    func sessionDidLock() {
        prompt = nil
        closeKeyPrompt()
        copy = nil
    }

    /// The session's other pending-upload notices describe the same record.
    private func refreshAfterChange() {
        refresh()
        session?.refreshPendingUploadState()
    }

    func check() async {
        guard canCheck else { return }
        isWorking = true
        defer { isWorking = false }
        refresh()
        guard let change, let reference = environment.reference(databaseID) else { return }
        let saver = environment.saver
        let downloaded: CloudKeyChangeCheck.CloudCopy
        do { downloaded = try await CloudKeyChangeCheck.download(for: reference, environment: saver) }
        catch { prompt = .checkFailed; return }
        copy = downloaded
        switch CloudKeyChangeCheck.finding(downloaded, for: change) {
        case .arrived: await finish()
        case .notArrived: prompt = .notChanged
        case .savedSince:
            guard session?.state == .unlocked, let oldKey = session?.compositeKey else { return }
            do {
                if try await opens(downloaded.data, with: oldKey) { prompt = .notChanged }
                else { await askForNewKey(change) }
            } catch { prompt = .failed(error.localizedDescription) }
        }
    }

    func selectKeyFile(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            keyFileData = try Data(contentsOf: url)
            keyFileName = url.lastPathComponent
            keyError = nil
        } catch { keyError = error.localizedDescription }
    }

    func checkNewKey() async {
        guard canCheckNewKey, let copy else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let key = try KDBXCrypto.compositeKey(password: newPassword.isEmpty ? nil : newPassword, keyFileData: keyFileData)
            if try await opens(copy.data, with: key) {
                closeKeyPrompt()
                await pause()
                await finish()
                return
            }
            rejectedKeys += 1
            // A typo looks exactly like a wrong key, so the first refusal only asks again.
            guard rejectedKeys > 1 else {
                keyError = String(localized: "This key doesn’t open the cloud copy. Check it and enter it again.")
                return
            }
            closeKeyPrompt()
            await show(.otherKey)
        } catch { keyError = error.localizedDescription }
    }

    func closeKeyPrompt() {
        asksForNewKey = false
        newPassword = ""
        keyFileData = nil
        keyFileName = nil
        keyError = nil
        rejectedKeys = 0
    }

    /// Returns true when the cloud file has other changes by now, so the user has to change the key again on top of them.
    func tryAgain() async -> Bool {
        guard canCheck, let change, let copy, let reference = environment.reference(databaseID) else { return false }
        isWorking = true
        defer { isWorking = false }
        let saver = environment.saver
        do {
            guard CloudKeyChangeCheck.finding(copy, for: change) == .notArrived else {
                try await discard(change, reference: reference)
                await session?.syncCloudNow()
                refreshAfterChange()
                return true
            }
            let result = try await CloudKeyChangeCheck.sendAgain(change, reference: reference, copy: copy, environment: saver)
            refreshAfterChange()
            // Anything but a confirmed upload leaves the section in place, asking for another check.
            if case .saved = result { await show(.changed) }
        } catch {
            refreshAfterChange()
            await show(.failed(error.localizedDescription))
        }
        return false
    }

    func keepOldKey() async {
        guard canCheck, let change, let reference = environment.reference(databaseID) else { return }
        isWorking = true
        defer { isWorking = false }
        do { try await discard(change, reference: reference) }
        catch { await show(.failed(error.localizedDescription)) }
        refreshAfterChange()
    }

    func startAgain() async {
        guard canCheck, let change, let reference = environment.reference(databaseID) else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await discard(change, reference: reference, keepingCacheBackup: true)
            refreshAfterChange()
            try await environment.sync(reference)
            session?.lockAfterKeyCheck()
        } catch {
            refreshAfterChange()
            await show(.failed(CloudProviderError.message(for: error)))
        }
    }

    /// The open session still uses the old key, so it cannot go on.
    func acknowledgeChange() { session?.lockAfterKeyCheck() }

    /// Moves on to another prompt once the current one has closed.
    func show(_ next: Prompt) async {
        await pause()
        prompt = next
    }

    private func finish() async {
        guard let change, let copy, let reference = environment.reference(databaseID) else { return }
        let saver = environment.saver
        do {
            try await Task.detached { try CloudKeyChangeCheck.finish(change, reference: reference, copy: copy, environment: saver) }.value
            if CloudKeyChangeCheck.finding(copy, for: change) == .savedSince, let updated = environment.reference(databaseID) {
                // The next open downloads it otherwise.
                try? await environment.sync(updated)
            }
            refreshAfterChange()
            prompt = .changed
        } catch {
            refreshAfterChange()
            prompt = .failed(error.localizedDescription)
        }
    }

    private func askForNewKey(_ change: PendingUploadQueue.StoredMarker) async {
        closeKeyPrompt()
        if let bookmark = change.marker.keyChange?.keyFileBookmarkData {
            keyFileData = await Task.detached { () -> Data? in
                guard let url = SecurityScopedBookmarkManager.resolveURL(from: bookmark)?.url else { return nil }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                return try? CoordinatedFileReader.readData(from: url)
            }.value
            if keyFileData != nil { keyFileName = change.marker.keyChange?.keyFileFilename }
        }
        asksForNewKey = true
    }

    private func discard(_ change: PendingUploadQueue.StoredMarker, reference: DatabaseReference, keepingCacheBackup: Bool = false) async throws {
        let saver = environment.saver
        try await Task.detached {
            try CloudKeyChangeCheck.discard(change, reference: reference, keepingCacheBackup: keepingCacheBackup, environment: saver)
        }.value
    }

    private func opens(_ data: Data, with key: SymmetricKey) async throws -> Bool {
        try await Task.detached(priority: .userInitiated) { try CloudKeyChangeCheck.opens(data, with: key) }.value
    }

    private func pause() async { try? await Task.sleep(for: environment.betweenPrompts) }
}
