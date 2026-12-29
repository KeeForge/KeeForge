import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// Something else happens while a cloud database is being opened, saved or synced: the database list
/// refreshes, AutoFill was just used, a waiting upload finishes, another device saves. Every test runs on
/// every provider in `CloudServiceStandIns`, through the provider, coordinator, saver, uploader and session
/// store the app ships. 1.24.0 cancelled an unlock in this situation (#449).
@MainActor
final class CloudTimingTests: XCTestCase {
    private let password = "testpassword123"

    override func setUp() async throws {
        try await super.setUp()
        await reset()
    }

    override func tearDown() async throws {
        await reset()
        try await super.tearDown()
    }

    private func reset() async {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
    }

    // MARK: - While unlocking

    /// AutoFill records a new "last opened" date; the app then comes to the front, starts the unlock and
    /// reloads its list.
    func testUnlockingRightAfterUsingAutoFillOpensTheDatabase() async throws {
        for moment in Moment.allCases {
            try await onEveryService { device in
                let opening = await device.startUnlock(heldAt: moment)
                DatabaseListStore.markDatabaseOpened(id: device.id)
                device.refreshList()
                await opening.release()

                device.expectUnlocked("AutoFill used \(moment)")
                try await device.expectASaveReachesTheService("After AutoFill")
            }
        }
    }

    /// A login saved from AutoFill uploads while the app unlocks, which gives the file a new revision.
    func testAWaitingUploadThatFinishesDuringTheUnlockKeepsIt() async throws {
        for moment in Moment.allCases {
            try await onEveryService(cached: true) { device in
                try await device.saveFromAutoFill("From AutoFill")
                let opening = await device.startUnlock(heldAt: moment)
                let outcome = await device.uploadWaitingChanges()
                XCTAssertEqual(outcome.drainedDatabaseIDs, [device.id], "\(device.name): the waiting upload did not finish")
                device.refreshList()
                await opening.release()

                device.expectUnlocked("upload finished \(moment)")
                XCTAssertTrue(device.openTitles.contains("From AutoFill"), "\(device.name), \(moment)")
                try await device.expectASaveReachesTheService("After Upload")
                XCTAssertTrue(try device.serviceTitles().contains("From AutoFill"), "\(device.name), \(moment)")
            }
        }
    }

    /// The bytes being opened are one revision behind when the unlock ends, so the next save must not replace
    /// the other device's change.
    func testAnotherDeviceSavingDuringTheUnlockIsNeverOverwritten() async throws {
        try await onEveryService { device in
            let gate = SaveGate()
            device.transfers.holdNextDownload(on: gate)
            let opening = Task { await device.session.unlock(password: device.password) }
            await gate.waitUntilStarted()
            try device.saveOnAnotherDevice("From Elsewhere")
            device.refreshList()
            await gate.open()
            await opening.value

            device.expectUnlocked("another device saved")
            try await device.add("Mine")
            _ = await device.uploadWaitingChanges()
            XCTAssertTrue(try device.serviceTitles().contains("From Elsewhere"), "\(device.name): the other device's change was overwritten")
            XCTAssertTrue(try device.deviceTitles().contains("Mine"), "\(device.name): this device's change was lost")
        }
    }

    // MARK: - While saving

    func testAListRefreshDuringAnUploadKeepsTheSaveAndTheNextOne() async throws {
        try await onEveryService { device in
            await device.unlock()
            try await device.add("First")
            let upload = await device.startHeldUpload()
            DatabaseListStore.markDatabaseOpened(id: device.id)
            device.refreshList()
            let outcome = await upload.release()

            XCTAssertEqual(outcome.drainedDatabaseIDs, [device.id], "\(device.name): \(String(describing: outcome.userIssue))")
            device.refreshList()
            device.expectUnlocked("list refreshed during an upload")
            XCTAssertTrue(try device.serviceTitles().contains("First"), device.name)
            try await device.expectASaveReachesTheService("Second")
        }
    }

    func testSyncNowDuringAnUploadKeepsTheSave() async throws {
        try await onEveryService { device in
            await device.unlock()
            try await device.add("Uploading")
            let upload = await device.startHeldUpload()
            await device.session.syncCloudNow()
            let outcome = await upload.release()

            XCTAssertEqual(outcome.drainedDatabaseIDs, [device.id], "\(device.name): \(String(describing: outcome.userIssue))")
            device.refreshList()
            device.expectUnlocked("Sync Now during an upload")
            XCTAssertTrue(device.openTitles.contains("Uploading"), device.name)
            XCTAssertTrue(try device.serviceTitles().contains("Uploading"), device.name)
            try await device.expectASaveReachesTheService("After Sync")
        }
    }

    func testAnotherDeviceSavingDuringAnUploadIsNeverOverwritten() async throws {
        try await onEveryService { device in
            await device.unlock()
            try await device.add("Mine")
            let upload = await device.startHeldUpload()
            try device.saveOnAnotherDevice("From Elsewhere")
            let outcome = await upload.release()

            XCTAssertTrue(outcome.drainedDatabaseIDs.isEmpty, "\(device.name): a refused upload was reported as sent")
            XCTAssertEqual(try device.serviceTitles().contains("From Elsewhere"), true, "\(device.name): the other device's change was overwritten")
            XCTAssertTrue(try device.deviceTitles().contains("Mine"), "\(device.name): this device's change was lost")
            XCTAssertFalse(try PendingUploadQueue.readJournal(for: device.id).isEmpty, "\(device.name): nothing is left to merge")
            device.refreshList()
            device.expectUnlocked("another device saved during an upload")
        }
    }

    // MARK: - Harness

    enum Moment: String, CaseIterable, CustomStringConvertible {
        case beforeTheFileIsRead, whileDecrypting
        var description: String { rawValue }
    }

    private func onEveryService(cached: Bool = false, _ body: (Device) async throws -> Void) async throws {
        let bytes = try Self.quickToOpenDatabase()
        for service in CloudServiceStandIns.all(holding: bytes) {
            defer { service.close() }
            let device = try Device(service: service, cached: cached, password: password)
            do { try await body(device) } catch { XCTFail("\(device.name): \(error)") }
            device.session.lock()
            await resetCredentialIdentityStoreState()
        }
    }

    /// The bundled database with a light key derivation: each run opens and writes it several times.
    private static func quickToOpenDatabase() throws -> Data {
        let bundle = Bundle(for: CloudTimingTests.self)
        let key = try KDBXTestFixture.test.compositeKey(in: bundle)
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: KDBXTestFixture.test.data(in: bundle), compositeKey: key, sessionKey: sessionKey)
        var header = parsed.header
        header.kdfParameters["I"] = .uint64(1)
        header.kdfParameters["M"] = .uint64(1024 * 1024)
        return try KDBXWriter.write(rootGroup: parsed.rootGroup, meta: parsed.meta, compositeKey: key, header: header,
                                    sessionKey: sessionKey, kdfPolicy: .mainApp)
    }

    /// Work parked at a gate.
    private struct Held<Value: Sendable> {
        let task: Task<Value, Never>
        let gate: SaveGate

        func release() async -> Value {
            await gate.open()
            return await task.value
        }
    }

    /// KeeForge on one device, with `service` in place of the real one.
    @MainActor
    private final class Device {
        let service: any CloudServiceStandIn
        let transfers: HeldTransferProvider
        let password: String
        let id: UUID
        private let store: DatabaseSessionStore
        private(set) var session: DatabaseViewModel
        private let reads = ReadHold()
        private let uploader: PendingUploadDrainer

        var name: String { service.kind.rawValue }

        init(service: any CloudServiceStandIn, cached: Bool, password: String) throws {
            self.service = service
            self.password = password
            let transfers = HeldTransferProvider(service.provider)
            self.transfers = transfers
            let file = CloudFile(id: service.fileID, name: "vault.kdbx", path: service.fileID, isFolder: false, modifiedDate: nil, size: nil)
            let reference = try DatabaseListStore.addCloud(provider: service.kind.rawValue, accountId: "acct-\(UUID().uuidString)", file: file)
            id = reference.id
            if cached { try DatabaseListStore.cacheDatabaseCopy(service.bytes, for: reference) }

            var saver = CloudDatabaseSaver.Environment.live
            saver.beginBackgroundTask = { _ in .invalid }
            saver.endBackgroundTask = { _ in }
            // The host app's own uploader must not race the one under test.
            saver.queue.postDarwinNotification = {}
            saver.getMetadata = { reference in
                let metadata = try Self.metadata(reference)
                return try await transfers.getMetadata(accountId: metadata.accountId, fileId: metadata.fileId)
            }
            saver.downloadRemoteData = { reference in
                let metadata = try Self.metadata(reference)
                return try await CloudDatabaseSaver.downloadRemoteSnapshot(provider: transfers, metadata: metadata).data
            }
            saver.upload = { reference, data, revision, progress in
                let metadata = try Self.metadata(reference)
                return try await transfers.upload(accountId: metadata.accountId, fileId: metadata.fileId, data: data,
                                                  expectedRev: revision, progress: progress)
            }
            saver.revisionIdentifiesContent = { _, revision in transfers.revisionIdentifiesContent(revision) }
            saver.writeGuarantee = { _, revision, count in transfers.writeGuarantee(expectedRev: revision, byteCount: count) }
            let environment = saver

            var drain = PendingUploadDrainer.Environment.live
            drain.beginBackgroundTask = { _ in .invalid }
            drain.endBackgroundTask = { _ in }
            drain.deliverMarker = { try await CloudDatabaseSaver.deliver($0, reference: $1, environment: environment) }
            uploader = PendingUploadDrainer(environment: drain)

            let reads = reads
            session = DatabaseViewModel(databaseReference: reference,
                cloudSyncOperation: { reference, progress in
                    await reads.pass(.beforeTheFileIsRead)
                    let result = try await CloudSyncCoordinator.syncIfNeededForOpen(
                        reference: reference, providerResolver: { _ in transfers }, progress: progress)
                    await reads.pass(.whileDecrypting)
                    return result
                },
                cloudRefreshOperation: { reference, progress in
                    try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, honorsManualSyncPolicy: false,
                                                                       providerResolver: { _ in transfers }, progress: progress)
                },
                cloudSaveOperation: { draft, reference, key, openSHA, remoteSHA, revision, newKey, settings in
                    try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key, openTimeSHA512: openSHA,
                        reconciledRemoteSHA512: remoteSHA, expectedRev: revision, kdfPolicy: .mainApp, newCompositeKey: newKey,
                        encryptionSettings: settings, environment: environment)
                },
                quickUnlockKeyPersistOperation: { _, _, _ in false })
            store = DatabaseSessionStore()
            _ = store.adopt(session)
        }

        nonisolated private static func metadata(_ reference: DatabaseReference) throws -> CloudSyncMetadata {
            guard let metadata = reference.cloudSyncMetadata else { throw SaveError.saveContextUnavailable }
            return metadata
        }

        // MARK: App

        /// What the database list does whenever the app comes to the front.
        func refreshList() { store.reconcileReferences(DatabaseListStore.databases) }

        func unlock() async {
            await session.unlock(password: password)
            expectUnlocked("setup")
        }

        func startUnlock(heldAt moment: Moment) async -> Held<Void> {
            let gate = SaveGate()
            reads.hold(moment, on: gate)
            refreshList()
            let session = session, password = password
            let opening = Task { @MainActor in _ = await session.unlock(password: password) }
            await gate.waitUntilStarted()
            return Held(task: opening, gate: gate)
        }

        func add(_ title: String) async throws {
            try session.applyEntryEdit(.createEntry(parentGroupID: XCTUnwrap(session.visibleRootGroupID),
                                                    draft: EntryDraftPayload(title: title, password: "p")))
            try await session.save()
        }

        func uploadWaitingChanges() async -> PendingUploadDrainer.DrainOutcome { await uploader.drain(databaseId: id) }

        func startHeldUpload() async -> Held<PendingUploadDrainer.DrainOutcome> {
            let gate = SaveGate()
            transfers.holdNextUpload(on: gate)
            let uploader = uploader, id = id
            let upload = Task { @MainActor in await uploader.drain(databaseId: id) }
            await gate.waitUntilStarted()
            return Held(task: upload, gate: gate)
        }

        /// Saves into the shared copy and queues the upload, as the extension does.
        func saveFromAutoFill(_ title: String) async throws {
            let reference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == id })
            let data = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
            let key = try KDBXTestFixture.test.compositeKey(in: Bundle(for: CloudTimingTests.self))
            let sessionKey = SymmetricKey(size: .bits256)
            let parsed = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: key, sessionKey: sessionKey)
            var environment = AutoFillSaveCoordinator.Environment.live
            environment.populateCredentialStore = { _, _ in }
            let result = try await AutoFillSaveCoordinator.saveNewEntry(
                draftPayload: EntryDraftPayload(title: title, username: "autofill", password: "secret", url: "https://example.com"),
                reference: reference, rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey, compositeKey: key,
                openTimeSHA512: FileDigest.sha512(data), environment: environment)
            guard case .saved = result else { throw SaveError.saveContextUnavailable }
        }

        // MARK: Another device

        func saveOnAnotherDevice(_ title: String) throws {
            let key = try KDBXTestFixture.test.compositeKey(in: Bundle(for: CloudTimingTests.self))
            let sessionKey = SymmetricKey(size: .bits256)
            let parsed = try KDBXParser.parseWithMetaAndHeader(data: service.bytes, compositeKey: key, sessionKey: sessionKey)
            let root = parsed.rootGroup
            let group = TestDatabaseSupport.visibleRootGroupID(in: root) == root.id ? root : root.groups[0]
            group.entries.append(KPEntry(title: title))
            service.saveElsewhere(try KDBXWriter.write(rootGroup: root, meta: parsed.meta, compositeKey: key, header: parsed.header,
                                                       sessionKey: sessionKey, kdfPolicy: .mainApp))
        }

        // MARK: Results

        var openTitles: Set<String> { Set(session.rootGroup?.allEntries.map(\.title) ?? []) }
        func serviceTitles() throws -> Set<String> { try titles(in: service.bytes) }
        func deviceTitles() throws -> Set<String> {
            let reference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == id })
            return try titles(in: Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)))
        }

        private func titles(in data: Data) throws -> Set<String> {
            let parsed = try KDBXParser.parseWithMeta(data: data, password: password, sessionKey: SymmetricKey(size: .bits256))
            return Set(parsed.rootGroup.allEntries.map(\.title))
        }

        func expectUnlocked(_ situation: String) {
            XCTAssertEqual(session.state, .unlocked, "\(name), \(situation)")
        }

        func expectASaveReachesTheService(_ title: String) async throws {
            guard session.state == .unlocked else { return }
            try await add(title)
            XCTAssertNil(session.saveConflict, "\(name): a conflict nobody caused")
            let outcome = await uploadWaitingChanges()
            XCTAssertEqual(outcome.drainedDatabaseIDs, [id], "\(name): \(String(describing: outcome.userIssue))")
            XCTAssertTrue(try serviceTitles().contains(title), "\(name): '\(title)' did not reach the service")
        }
    }
}

/// Parks the open's cloud read at one moment.
private final class ReadHold: @unchecked Sendable {
    private let lock = NSLock()
    private var held: (moment: CloudTimingTests.Moment, gate: SaveGate)?

    func hold(_ moment: CloudTimingTests.Moment, on gate: SaveGate) { lock.withLock { held = (moment, gate) } }

    func pass(_ moment: CloudTimingTests.Moment) async {
        let gate = lock.withLock { () -> SaveGate? in
            guard held?.moment == moment else { return nil }
            defer { held = nil }
            return held?.gate
        }
        guard let gate else { return }
        await gate.signalStarted()
        await gate.waitUntilOpen()
    }
}
