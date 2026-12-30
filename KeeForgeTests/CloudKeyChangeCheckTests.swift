import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// A cloud master-key change whose upload was never answered, settled by reading the cloud file.
@MainActor
final class CloudKeyChangeCheckTests: XCTestCase {
    /// The provider's file. `losesResponses` stores or drops an upload, then fails as a cut connection does.
    private final class Cloud: @unchecked Sendable {
        enum Fault { case none, dropped, storedWithoutAnswer }
        private let lock = NSLock()
        private var bytes: Data
        private var revision = 1
        private var uploadCount = 0
        private var fault: Fault
        private var failure: CloudProviderError?

        init(_ bytes: Data, fault: Fault) { self.bytes = bytes; self.fault = fault }
        var data: Data { lock.withLock { bytes } }
        var uploads: Int { lock.withLock { uploadCount } }
        func set(fault: Fault) { lock.withLock { self.fault = fault } }
        func goOffline(_ error: CloudProviderError = .networkUnavailable) { lock.withLock { failure = error } }
        func goOnline() { lock.withLock { failure = nil } }
        func replace(with data: Data) { lock.withLock { bytes = data; revision += 1 } }
        func metadata() throws -> CloudFileMetadata {
            try lock.withLock {
                if let failure { throw failure }
                return .init(modifiedDate: .now, contentHash: nil, size: Int64(bytes.count), rev: "rev-\(revision)")
            }
        }
        func download() throws -> Data {
            try lock.withLock {
                if let failure { throw failure }
                return bytes
            }
        }
        func upload(_ data: Data, expecting rev: String?) throws -> CloudFileMetadata {
            try lock.withLock {
                uploadCount += 1
                if fault == .dropped { throw CloudProviderError.networkUnavailable }
                guard rev == nil || rev == "rev-\(revision)" else { throw CloudProviderError.conflict(remoteRev: "rev-\(revision)") }
                bytes = data
                revision += 1
                if fault == .storedWithoutAnswer { throw CloudProviderError.networkUnavailable }
                return .init(modifiedDate: .now, contentHash: nil, size: Int64(data.count), rev: "rev-\(revision)")
            }
        }
        var environment: CloudDatabaseSaver.Environment {
            var environment = CloudDatabaseSaver.Environment.live
            environment.beginBackgroundTask = { _ in .invalid }
            environment.endBackgroundTask = { _ in }
            environment.getMetadata = { [self] _ in try metadata() }
            environment.downloadRemoteData = { [self] _ in try download() }
            environment.upload = { [self] _, data, rev, _ in try upload(data, expecting: rev) }
            environment.uploadObserved = nil
            environment.revisionIdentifiesContent = { _, rev in rev != nil }
            return environment
        }
    }

    private struct Lost {
        let reference: DatabaseReference
        let cloud: Cloud
        let original: Data
        let session: DatabaseViewModel
        let model: CloudKeyCheckViewModel
        var change: PendingUploadQueue.StoredMarker? { CloudKeyChangeCheck.pendingChange(for: reference.id) }
        var current: DatabaseReference? { DatabaseListStore.databases.first { $0.id == reference.id } }
        var cache: Data? { try? Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)) }
        var backups: [Data] { DatabaseListStore.recentBackups(for: reference).compactMap { try? Data(contentsOf: $0) } }
    }

    private let password = KDBXTestFixture.test.password
    private let newPassword = "lost-cloud-rekey"

    override func setUp() async throws { try await super.setUp(); clear() }
    override func tearDown() async throws { clear(); try await super.tearDown() }
    private func clear() {
        DatabaseListStore.clearAll()
        try? PendingUploadQueue.clearAll()
        PendingLocalSaveStore.clearAll()
    }

    private func key(_ password: String) throws -> SymmetricKey { try KDBXCrypto.compositeKey(password: password, keyFileData: nil) }

    /// `bytes` re-encrypted with one more entry, as another device would save it.
    private func savedElsewhere(_ bytes: Data, password: String, newPassword: String? = nil) throws -> Data {
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: bytes, compositeKey: key(password), sessionKey: sessionKey)
        let draft = try DatabaseDraft(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey).apply(.createEntry(
            parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup),
            draft: EntryDraftPayload(title: "Saved elsewhere", password: "secret")))
        return try CloudDatabaseSaver.Environment.live.encryptDraft(draft, key(newPassword ?? password), parsed.header, .mainApp).data
    }

    private let yubiKey = HardwareKeyConfiguration(transport: .nfc, slot: .two)

    private func yubiKeyKey(_ password: String, opening data: Data) throws -> SymmetricKey {
        let challenge = try ChallengeResponseKey.challenge(forDatabase: data)
        return try ChallengeResponseKey.compositeKey(preKey: KDBXCrypto.preKey(password: password, keyFileData: nil),
                                                     response: YubiKeyEmulator.response(to: challenge), challenge: challenge)
    }

    private func loseKeyChange(_ fault: Cloud.Fault, adding hardwareKey: HardwareKeyConfiguration? = nil) async throws -> Lost {
        let original = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        let file = CloudFile(id: "/rekey.kdbx", name: "rekey.kdbx", path: "/rekey.kdbx", isFolder: false, modifiedDate: nil, size: nil)
        var reference = try DatabaseListStore.addCloud(provider: CloudProviderKind.webDAV.rawValue, accountId: "account", file: file)
        reference.updateCloudSyncMetadata { $0.remoteRev = "rev-1" }
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(original, for: reference)
        let cloud = Cloud(original, fault: fault)
        let saver = cloud.environment
        let session = DatabaseViewModel(databaseReference: reference, cloudSyncOperation: { reference, _ in
            let url = DatabaseListStore.cacheLocation(for: reference)
            return CloudSyncResolution(reference: reference, localURL: url, data: try Data(contentsOf: url), status: .refreshSkipped)
        }, cloudSaveOperation: { draft, reference, key, sha, remoteSHA, rev, newKey, settings in
            try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key, openTimeSHA512: sha,
                reconciledRemoteSHA512: remoteSHA, expectedRev: rev, kdfPolicy: .mainApp, newCompositeKey: newKey,
                encryptionSettings: settings, environment: saver)
        }, hardwareKeyResponseOperation: { challenge, _ in YubiKeyEmulator.response(to: challenge) })
        let opened = await session.unlock(password: password)
        XCTAssertTrue(opened)
        do {
            try await session.changeMasterKey(newPassword: newPassword, newKeyFileData: nil, newKeyFileBookmarkData: nil, newKeyFileFilename: nil,
                                              newHardwareKey: hardwareKey.map { .set($0) } ?? .keep)
            XCTFail("The answer was lost")
        } catch {}
        cloud.set(fault: .none)
        var environment = CloudKeyCheckViewModel.Environment()
        environment.saver = saver
        environment.betweenPrompts = .zero
        environment.hardwareKeyResponse = { challenge, _ in YubiKeyEmulator.response(to: challenge) }
        environment.sync = { reference in
            guard try PendingUploadQueue.readJournal(for: reference.id).isEmpty else { throw SaveError.saveContextUnavailable }
            try DatabaseListStore.cacheDatabaseCopy(cloud.download(), for: reference)
        }
        let model = CloudKeyCheckViewModel(databaseID: reference.id, session: session, environment: environment)
        session.cloudKeyCheck = model
        model.refresh()
        XCTAssertTrue(model.isPending)
        XCTAssertEqual(cloud.uploads, 1)
        return Lost(reference: reference, cloud: cloud, original: original, session: session, model: model)
    }

    /// Settling a change that added a YubiKey also tells the unlock page to ask for it.
    func testAChangeThatAddedAYubiKeyArrivedAndInstallsIt() async throws {
        let lost = try await loseKeyChange(.storedWithoutAnswer, adding: yubiKey)
        XCTAssertNil(lost.current?.hardwareKey)

        await lost.model.check()

        XCTAssertEqual(lost.model.prompt, .changed)
        XCTAssertFalse(lost.model.isPending)
        XCTAssertEqual(lost.current?.hardwareKey, yubiKey)
        let cache = try XCTUnwrap(lost.cache)
        XCTAssertTrue(try CloudKeyChangeCheck.opens(cache, with: yubiKeyKey(newPassword, opening: cache)))
    }

    func testANewKeyWithAYubiKeyOpensACloudCopySavedSince() async throws {
        let lost = try await loseKeyChange(.storedWithoutAnswer, adding: yubiKey)
        let sent = lost.cloud.data
        let sessionKey = SymmetricKey(size: .bits256)
        let opened = try KDBXParser.parseWithMetaAndHeader(data: sent, compositeKey: yubiKeyKey(newPassword, opening: sent), sessionKey: sessionKey)
        var header = opened.header
        let salt = Data(repeating: 9, count: 32)
        header.kdfParameters["S"] = .bytes(salt)
        let challenge = try ChallengeResponseKey.challenge(forSalt: salt)
        let key = try ChallengeResponseKey.compositeKey(preKey: KDBXCrypto.preKey(password: newPassword, keyFileData: nil),
                                                        response: YubiKeyEmulator.response(to: challenge), challenge: challenge)
        lost.cloud.replace(with: try DatabaseDraft(rootGroup: opened.rootGroup, meta: opened.meta, sessionKey: sessionKey)
            .write(compositeKey: key, header: header, kdfPolicy: .mainApp))

        await lost.model.check()
        XCTAssertTrue(lost.model.asksForNewKey)
        XCTAssertEqual(lost.model.newHardwareKey, yubiKey)
        lost.model.newPassword = "wrong"
        await lost.model.checkNewKey()
        XCTAssertNotNil(lost.model.keyError)
        lost.model.newPassword = newPassword
        await lost.model.checkNewKey()

        XCTAssertEqual(lost.model.prompt, .changed)
        XCTAssertFalse(lost.model.isPending)
        XCTAssertEqual(lost.current?.hardwareKey, yubiKey)
    }

    private func assertUsable(_ lost: Lost, with password: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: lost.reference.id).isEmpty, file: file, line: line)
        XCTAssertFalse(lost.model.isPending, file: file, line: line)
        XCTAssertTrue(try CloudKeyChangeCheck.opens(XCTUnwrap(lost.cache), with: key(password)), file: file, line: line)
    }

    func testAnUploadThatArrivedIsFinishedWithoutSendingOrAskingForAKey() async throws {
        let lost = try await loseKeyChange(.storedWithoutAnswer)
        XCTAssertEqual(lost.cache, lost.original)
        await lost.model.check()
        XCTAssertEqual(lost.model.prompt, .changed)
        XCTAssertFalse(lost.model.asksForNewKey)
        try assertUsable(lost, with: newPassword)
        XCTAssertEqual(lost.cloud.uploads, 1)
        XCTAssertEqual(lost.cache, lost.cloud.data)
        XCTAssertNotEqual(lost.current?.cloudSyncMetadata?.keyEpoch, lost.reference.cloudSyncMetadata?.keyEpoch)
        XCTAssertEqual(lost.current?.cloudSyncMetadata?.remoteRev, "rev-2")
        lost.model.acknowledgeChange()
        XCTAssertEqual(lost.session.state, .locked)
        XCTAssertEqual(lost.session.databaseReference, lost.current)
        let opened = await lost.session.unlock(password: newPassword)
        XCTAssertTrue(opened)
    }

    func testAnUploadThatNeverArrivedIsSentAgainOnlyWhenAsked() async throws {
        let lost = try await loseKeyChange(.dropped)
        await lost.model.check()
        XCTAssertEqual(lost.model.prompt, .notChanged)
        XCTAssertEqual(lost.cloud.uploads, 1)
        XCTAssertNotNil(lost.change)
        await lost.model.tryAgain()
        XCTAssertFalse(lost.model.changesKeyAgain)
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck, "It stays closed until the user has read the result")
        XCTAssertEqual(lost.model.prompt, .changed)
        XCTAssertEqual(lost.cloud.uploads, 2)
        try assertUsable(lost, with: newPassword)
        XCTAssertTrue(try CloudKeyChangeCheck.opens(lost.cloud.data, with: key(newPassword)))
    }

    func testALateArrivalStopsTheSecondUploadAndTheNextCheckFinishes() async throws {
        let lost = try await loseKeyChange(.dropped)
        let payload = try PendingUploadQueue.readImmutablePayload(XCTUnwrap(lost.change))
        await lost.model.check()
        lost.cloud.replace(with: payload)
        await lost.model.tryAgain()
        XCTAssertEqual(lost.cloud.uploads, 1)
        XCTAssertTrue(lost.model.isPending)
        await lost.model.check()
        XCTAssertEqual(lost.model.prompt, .changed)
        try assertUsable(lost, with: newPassword)
        XCTAssertEqual(lost.cloud.uploads, 1)
    }

    func testAnotherDevicesSaveIsNotOverwrittenByTryingAgain() async throws {
        let lost = try await loseKeyChange(.dropped)
        await lost.model.check()
        let other = try savedElsewhere(lost.original, password: password)
        lost.cloud.replace(with: other)
        await lost.model.tryAgain()
        XCTAssertEqual(lost.cloud.uploads, 1)
        XCTAssertEqual(lost.cloud.data, other)
        XCTAssertTrue(lost.model.isPending)
    }

    func testKeepingTheOldKeyBacksUpTheChangeAndUnblocksTheDatabase() async throws {
        let lost = try await loseKeyChange(.dropped)
        let payload = try PendingUploadQueue.readImmutablePayload(XCTUnwrap(lost.change))
        await lost.model.check()
        await lost.model.keepOldKey()
        try assertUsable(lost, with: password)
        XCTAssertEqual(lost.cache, lost.original)
        XCTAssertEqual(Set(lost.backups), [payload, lost.original])
        XCTAssertEqual(lost.cloud.uploads, 1)
        XCTAssertEqual(lost.session.state, .unlocked)
        XCTAssertEqual(DatabaseListStore.remove(observed: try XCTUnwrap(lost.current)), .removed)
    }

    func testASaveSinceTheChangeIsRecognizedByItsKey() async throws {
        let lost = try await loseKeyChange(.storedWithoutAnswer)
        lost.cloud.replace(with: try savedElsewhere(lost.cloud.data, password: newPassword))
        await lost.model.check()
        XCTAssertTrue(lost.model.asksForNewKey)
        XCTAssertNil(lost.model.prompt)
        lost.model.newPassword = "typo"
        await lost.model.checkNewKey()
        XCTAssertNotNil(lost.model.keyError)
        XCTAssertTrue(lost.model.asksForNewKey)
        lost.model.newPassword = newPassword
        await lost.model.checkNewKey()
        XCTAssertFalse(lost.model.asksForNewKey)
        XCTAssertTrue(lost.model.newPassword.isEmpty)
        XCTAssertEqual(lost.model.prompt, .changed)
        try assertUsable(lost, with: newPassword)
        XCTAssertEqual(lost.cache, lost.cloud.data)
        XCTAssertNil(lost.current?.cloudSyncMetadata?.remoteRev, "The checked file is not the one that was sent")
        XCTAssertEqual(lost.cloud.uploads, 1)
    }

    func testASaveUnderTheOldKeyAsksToChangeTheKeyAgain() async throws {
        let lost = try await loseKeyChange(.dropped)
        let other = try savedElsewhere(lost.original, password: password)
        lost.cloud.replace(with: other)
        await lost.model.check()
        XCTAssertEqual(lost.model.prompt, .notChanged)
        await lost.model.tryAgain()
        XCTAssertTrue(lost.model.changesKeyAgain)
        XCTAssertEqual(lost.session.state, .unlocked)
        XCTAssertFalse(lost.session.isReadOnly)
        try assertUsable(lost, with: password)
        XCTAssertEqual(lost.cloud.data, other)
        XCTAssertEqual(lost.cloud.uploads, 1)
    }

    func testAnotherKeyKeepsEverythingUntilStartingAgain() async throws {
        let lost = try await loseKeyChange(.dropped)
        let payload = try PendingUploadQueue.readImmutablePayload(XCTUnwrap(lost.change))
        lost.cloud.replace(with: try savedElsewhere(lost.original, password: password, newPassword: "third key"))
        await lost.model.check()
        lost.model.newPassword = newPassword
        await lost.model.checkNewKey()
        XCTAssertNil(lost.model.prompt)
        await lost.model.checkNewKey()
        XCTAssertEqual(lost.model.prompt, .otherKey)
        XCTAssertNotNil(lost.change)
        XCTAssertEqual(lost.cache, lost.original)
        await lost.model.startAgain()
        try assertUsable(lost, with: "third key")
        XCTAssertEqual(Set(lost.backups), [payload, lost.original])
        XCTAssertEqual(lost.session.state, .locked)
        XCTAssertEqual(lost.cloud.uploads, 1)
    }

    func testAFailedCheckChangesNothing() async throws {
        let lost = try await loseKeyChange(.storedWithoutAnswer)
        let before = try XCTUnwrap(lost.change)
        lost.cloud.goOffline()
        await lost.model.check()
        XCTAssertEqual(lost.model.checkFailure, .unreachable)
        XCTAssertNil(lost.model.prompt)
        XCTAssertEqual(lost.change?.marker, before.marker)
        XCTAssertEqual(lost.cache, lost.original)
    }

    func testAnOpenDatabaseIsClosedToEverythingUntilTheChangeIsChecked() async throws {
        let lost = try await loseKeyChange(.dropped)
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck)
        XCTAssertTrue(lost.session.holdsOpenDatabase)
        XCTAssertFalse(lost.model.offersReadOnly)
        lost.model.continueReadOnly()
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck, "Read-only is no way around the check")
        await lost.model.check()
        await lost.model.keepOldKey()
        XCTAssertEqual(lost.session.state, .unlocked)
        XCTAssertFalse(lost.session.isReadOnly)
    }

    func testAFailedCheckOffersReadOnlyUntilTheNextCheckOrLock() async throws {
        let lost = try await loseKeyChange(.storedWithoutAnswer)
        lost.cloud.goOffline()
        await lost.model.check()
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck)
        lost.model.continueReadOnly()
        XCTAssertEqual(lost.session.state, .unlocked)
        XCTAssertTrue(lost.session.isReadOnly)
        XCTAssertThrowsError(try lost.session.createGroup(named: "Refused", in: XCTUnwrap(lost.session.visibleRootGroupID)))
        await lost.model.check()
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck)
        lost.model.continueReadOnly()
        lost.session.lock()
        let opened = await lost.session.unlock(password: password)
        XCTAssertTrue(opened)
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck)
        XCTAssertFalse(lost.model.offersReadOnly)
    }

    func testSigningInAgainRepeatsTheCheck() async throws {
        let lost = try await loseKeyChange(.dropped)
        lost.cloud.goOffline(.notAuthenticated)
        await lost.model.check()
        XCTAssertEqual(lost.model.checkFailure, .signInNeeded)
        XCTAssertTrue(lost.model.offersReadOnly)
        await lost.model.reconnect { throw CloudProviderError.authenticationCancelled }
        XCTAssertNil(lost.model.prompt)
        XCTAssertEqual(lost.model.checkFailure, .signInNeeded)
        await lost.model.reconnect { lost.cloud.goOnline() }
        XCTAssertNil(lost.model.checkFailure)
        XCTAssertEqual(lost.model.prompt, .notChanged)
    }

    func testUnsavedEditorTextStaysOnScreenUntilItIsGone() async throws {
        let lost = try await loseKeyChange(.dropped)
        let editor = UUID()
        lost.session.setEditorHasUnsavedChanges(true, editorID: editor)
        XCTAssertEqual(lost.session.state, .unlocked)
        XCTAssertTrue(lost.session.isReadOnly)
        XCTAssertFalse(lost.model.canCheck)
        lost.session.setEditorHasUnsavedChanges(false, editorID: editor)
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck)
    }

    func testAnArrivedChangeEndsTheSessionOnlyAfterItIsAcknowledged() async throws {
        let lost = try await loseKeyChange(.storedWithoutAnswer)
        await lost.model.check()
        XCTAssertFalse(lost.model.isPending)
        XCTAssertEqual(lost.session.state, .awaitingKeyCheck)
        lost.model.acknowledgeChange()
        XCTAssertEqual(lost.session.state, .locked)
        let opened = await lost.session.unlock(password: newPassword)
        XCTAssertTrue(opened)
        XCTAssertEqual(lost.session.state, .unlocked)
    }

    func testTheSessionShowsTheNoticeAsSoonAsTheChangeIsLostAndTheUnlockNoteAfterLocking() async throws {
        let lost = try await loseKeyChange(.dropped)
        XCTAssertTrue(lost.session.cloudKeyCheck.isPending)
        XCTAssertFalse(CloudSyncControls.showsPendingUploadNote(for: lost.session))
        lost.session.cloudKeyCheck.prompt = .notChanged
        lost.session.lock()
        XCTAssertNil(lost.session.cloudKeyCheck.prompt)
        XCTAssertTrue(lost.session.cloudKeyCheck.isPending)
        XCTAssertNil(lost.session.cloudKeyCheck.keyError)
        let withNewKey = await lost.session.unlock(password: newPassword)
        XCTAssertFalse(withNewKey)
        let withOldKey = await lost.session.unlock(password: password)
        XCTAssertTrue(withOldKey)
        XCTAssertTrue(lost.session.cloudKeyCheck.isPending)
    }

    func testSettlingTheChangeClearsTheSessionsNotice() async throws {
        let lost = try await loseKeyChange(.dropped)
        await lost.model.check()
        await lost.model.keepOldKey()
        XCTAssertFalse(lost.session.cloudKeyCheck.isPending)
        XCTAssertFalse(lost.session.hasPendingCloudUploads)
    }

    #if os(macOS)
    func testTheWindowStatusNamesTheKeyChangeInsteadOfAPendingUpload() async throws {
        var state = MacDatabaseStatus.State()
        state.storage = .cloud(provider: "WebDAV")
        state.pendingUploads = .init(waiting: 1, conflicts: 1)
        state.hasPendingUploadConflict = true
        state.keyChangeNotice = "Notice"
        state.canCheckKeyChange = true
        let status = MacDatabaseStatus(state)
        XCTAssertEqual(status.line.state, String(localized: "Key change not confirmed"))
        XCTAssertNil(status.action)
        XCTAssertEqual(status.notices.map(\.kind), [.keyChange])
        XCTAssertEqual(status.notices.first?.action, .checkCloudCopy)
        XCTAssertEqual(status.notices.first?.isActionEnabled, true)
    }
    #endif

    func testARunningUploadIsNotOfferedForChecking() async throws {
        let lost = try await loseKeyChange(.dropped)
        let change = try XCTUnwrap(lost.change)
        let attempt = try XCTUnwrap(change.marker.uploadAttemptID)
        await CloudDatabaseSaver.LiveUploads.shared.begin(attempt, database: lost.reference.id)
        XCTAssertNil(lost.change)
        XCTAssertThrowsError(try CloudKeyChangeCheck.discard(change, reference: lost.reference))
        CloudDatabaseSaver.LiveUploads.shared.end(attempt)
        XCTAssertNotNil(lost.change)
    }
}
