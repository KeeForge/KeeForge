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
        case failed(String)
    }

    /// Why the cloud file could not be read.
    enum CheckFailure: Equatable {
        case unreachable
        case signInNeeded
    }

    struct Environment {
        var saver: CloudDatabaseSaver.Environment = .live
        var reference: @MainActor (UUID) -> DatabaseReference? = { id in DatabaseListStore.databases.first { $0.id == id } }
        /// Replaces the copy on this device with the cloud's.
        var sync: @Sendable (DatabaseReference) async throws -> Void = { reference in
            _ = try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, honorsManualSyncPolicy: false,
                                                                   allowCachedFallback: false)
        }
        var hardwareKeyResponse: @MainActor (Data, HardwareKeyConfiguration) async throws -> Data = { challenge, configuration in
            try await HardwareKeyService.response(to: challenge, using: configuration)
        }
        /// An alert cannot appear while another alert or a sheet is still closing.
        var betweenPrompts: Duration = .milliseconds(500)
    }

    var prompt: Prompt?
    var asksForNewKey = false
    var newPassword = "" { didSet { if newPassword != oldValue { keyError = nil } } }
    private(set) var keyFileName: String?
    private(set) var keyError: String?
    /// The YubiKey the new key needs, asked together with the password and key file.
    private(set) var newHardwareKey: HardwareKeyConfiguration?
    private(set) var isPending = false
    private(set) var isWorking = false
    private(set) var checkFailure: CheckFailure?
    /// Offered only after a check that did not settle the change, so it never replaces the check.
    private(set) var offersReadOnly = false
    /// The user looks up entries for now; the check stays one tap away.
    private(set) var continuesReadOnly = false
    /// The check led to another key change, which the open database starts.
    var changesKeyAgain = false
    /// The device's copy has a new key by now, so the session ends once the user has read that.
    private var endsSession = false
    private var lockCycle = 0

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

    /// Edits begun while the upload was still running keep the database on screen until they are gone: hiding it would drop them.
    var isBlocking: Bool { (isPending || isWorking || endsSession) && !continuesReadOnly && !hasUnsavedChanges }
    var hasUnsavedChanges: Bool { session.map { $0.isDirty || $0.hasUnsavedEditor } ?? false }
    var canCheck: Bool { !isWorking && !hasUnsavedChanges && session?.isSaving != true }
    var canCheckNewKey: Bool { !isWorking && (!newPassword.isEmpty || keyFileData != nil || newHardwareKey != nil) }

    var noticeText: String {
        String(localized: "Your master key change isn’t confirmed, so this database is read-only.")
    }

    func refresh() {
        change = CloudKeyChangeCheck.pendingChange(for: databaseID, queue: environment.saver.queue)
        if isPending != (change != nil) { isPending = change != nil }
    }

    func sessionDidLock() {
        lockCycle += 1
        prompt = nil
        closeKeyPrompt()
        copy = nil
        checkFailure = nil
        offersReadOnly = false
        continuesReadOnly = false
        changesKeyAgain = false
        endsSession = false
    }

    /// The session's other pending-upload notices describe the same record.
    private func refreshAfterChange() {
        refresh()
        if !isPending { continuesReadOnly = false; offersReadOnly = false }
        session?.refreshPendingUploadState()
    }

    func check() async {
        guard canCheck else { return }
        isWorking = true
        continuesReadOnly = false
        checkFailure = nil
        let cycle = lockCycle
        defer { isWorking = false }
        refresh()
        guard let change, let reference = environment.reference(databaseID) else { return }
        let saver = environment.saver
        let downloaded: CloudKeyChangeCheck.CloudCopy
        do { downloaded = try await CloudKeyChangeCheck.download(for: reference, environment: saver) }
        catch {
            guard cycle == lockCycle else { return }
            checkFailure = Self.needsSignIn(error) ? .signInNeeded : .unreachable
            offersReadOnly = true
            return
        }
        guard cycle == lockCycle else { return }
        copy = downloaded
        switch CloudKeyChangeCheck.finding(downloaded, for: change) {
        case .arrived: await finish()
        case .notArrived: prompt = .notChanged
        case .savedSince:
            offersReadOnly = true
            guard let session, session.holdsOpenDatabase else { return }
            do {
                // Another app may have saved it with the old key and a new YubiKey challenge.
                guard let oldKey = try await session.compositeKey(opening: downloaded.data) else { return }
                let opensWithOldKey = try await opens(downloaded.data, with: oldKey)
                guard cycle == lockCycle else { return }
                if opensWithOldKey { prompt = .notChanged }
                else { await askForNewKey(change, cycle: cycle) }
            } catch {
                guard cycle == lockCycle else { return }
                prompt = .failed(DatabaseOpenFailure.message(for: error))
            }
        }
    }

    func continueReadOnly() {
        guard offersReadOnly, !isWorking else { return }
        continuesReadOnly = true
    }

    /// Signs in to the cloud account again, then checks.
    func reconnect(_ authenticate: () async throws -> Void) async {
        guard canCheck else { return }
        let cycle = lockCycle
        isWorking = true
        do {
            try await authenticate()
            isWorking = false
        } catch {
            isWorking = false
            guard cycle == lockCycle, (error as? CloudProviderError) != .authenticationCancelled else { return }
            prompt = .failed(CloudProviderError.message(for: error))
            return
        }
        guard cycle == lockCycle else { return }
        await check()
    }

    private static func needsSignIn(_ error: Error) -> Bool {
        [.notAuthenticated, .writeScopeRequired].contains(error as? CloudProviderError)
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
            let cycle = lockCycle
            let key = try await newKey(opening: copy.data)
            guard cycle == lockCycle else { return }
            let opensCopy = try await opens(copy.data, with: key)
            guard cycle == lockCycle else { return }
            if opensCopy {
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
        } catch { keyError = DatabaseOpenFailure.message(for: error) }
    }

    private func newKey(opening data: Data) async throws -> SymmetricKey {
        let password = newPassword.isEmpty ? nil : newPassword
        guard let newHardwareKey else { return try KDBXCrypto.compositeKey(password: password, keyFileData: keyFileData) }
        let preKey = try KDBXCrypto.preKey(password: password, keyFileData: keyFileData)
        let challenge = try ChallengeResponseKey.challenge(forDatabase: data)
        var response = try await environment.hardwareKeyResponse(challenge, newHardwareKey)
        defer { SecureWipe.wipe(&response) }
        return ChallengeResponseKey.compositeKey(preKey: preKey, response: response, challenge: challenge)
    }

    func closeKeyPrompt() {
        asksForNewKey = false
        newPassword = ""
        keyFileData = nil
        keyFileName = nil
        newHardwareKey = nil
        keyError = nil
        rejectedKeys = 0
    }

    /// When the cloud file has other changes by now, the user has to change the key again on top of them.
    func tryAgain() async {
        guard canCheck, let change, let copy, let reference = environment.reference(databaseID) else { return }
        isWorking = true
        defer { isWorking = false }
        let saver = environment.saver
        let cycle = lockCycle
        do {
            guard CloudKeyChangeCheck.finding(copy, for: change) == .notArrived else {
                try await discard(change, reference: reference)
                await session?.syncCloudNow()
                refreshAfterChange()
                changesKeyAgain = session?.holdsOpenDatabase == true
                return
            }
            let result = try await CloudKeyChangeCheck.sendAgain(change, reference: reference, copy: copy, environment: saver)
            refreshAfterChange()
            // Anything but a confirmed upload leaves the screen in place, asking for another check.
            if case .saved = result, cycle == lockCycle {
                endsSession = true
                await show(.changed)
            }
        } catch {
            refreshAfterChange()
            offersReadOnly = isPending
            await show(.failed(error.localizedDescription))
        }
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
        let cycle = lockCycle
        await pause()
        guard cycle == lockCycle else { return }
        prompt = next
    }

    private func finish() async {
        guard let change, let copy, let reference = environment.reference(databaseID) else { return }
        let saver = environment.saver
        let cycle = lockCycle
        do {
            try await Task.detached { try CloudKeyChangeCheck.finish(change, reference: reference, copy: copy, environment: saver) }.value
            if CloudKeyChangeCheck.finding(copy, for: change) == .savedSince, let updated = environment.reference(databaseID) {
                // The next open downloads it otherwise.
                try? await environment.sync(updated)
            }
            refreshAfterChange()
            guard cycle == lockCycle else { return }
            endsSession = true
            prompt = .changed
        } catch {
            refreshAfterChange()
            guard cycle == lockCycle else { return }
            offersReadOnly = isPending
            prompt = .failed(error.localizedDescription)
        }
    }

    private func askForNewKey(_ change: PendingUploadQueue.StoredMarker, cycle: Int) async {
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
        guard cycle == lockCycle else { return closeKeyPrompt() }
        newHardwareKey = change.marker.keyChange?.hardwareKey(replacing: environment.reference(databaseID)?.hardwareKey)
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
