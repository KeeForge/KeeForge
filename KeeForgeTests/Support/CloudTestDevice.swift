import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// KeeForge on one device with one database on a cloud service, through the sync coordinator, saver, uploader
/// and session store the app ships. `CloudTimingTests` gives it stand-ins; `RealCloudServiceTests` real accounts.
@MainActor
final class CloudTestDevice {
    enum Moment: String, CaseIterable, CustomStringConvertible, Sendable {
        case beforeTheFileIsRead, whileDecrypting
        var description: String { rawValue }
    }

    nonisolated static let password = "testpassword123"

    let service: any CloudService
    let transfers: HeldTransferProvider
    let id: UUID
    private let store: DatabaseSessionStore
    private(set) var session: DatabaseViewModel
    private let reads = ReadHold()
    private let uploader: PendingUploadDrainer

    var name: String { service.kind.rawValue }

    init(service: any CloudService, cachedCopy: Data? = nil) throws {
        self.service = service
        let transfers = HeldTransferProvider(service.provider)
        self.transfers = transfers
        let file = CloudFile(id: service.fileID, name: (service.fileID as NSString).lastPathComponent, path: service.fileID, isFolder: false, modifiedDate: nil, size: nil)
        let reference = try DatabaseListStore.addCloud(provider: service.kind.rawValue, accountId: service.accountID, file: file)
        id = reference.id
        if let cachedCopy { try DatabaseListStore.cacheDatabaseCopy(cachedCopy, for: reference) }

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
        await session.unlock(password: Self.password)
        expectUnlocked("setup")
    }

    func startUnlock(heldAt moment: Moment) async -> Held<Void> {
        let gate = SaveGate()
        reads.hold(moment, on: gate)
        refreshList()
        let session = session
        let opening = Task { @MainActor in _ = await session.unlock(password: Self.password) }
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
        let key = try KDBXTestFixture.test.compositeKey(in: Bundle(for: CloudTestDevice.self))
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

    /// Reads the file and writes it back over the revision it read, past any hold or outage of this device's.
    func saveOnAnotherDevice(_ title: String) async throws {
        let revision = try await service.provider.getMetadata(accountId: service.accountID, fileId: service.fileID).rev
        let key = try KDBXTestFixture.test.compositeKey(in: Bundle(for: CloudTestDevice.self))
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: await bytesOnService(), compositeKey: key, sessionKey: sessionKey)
        let root = parsed.rootGroup
        let group = TestDatabaseSupport.visibleRootGroupID(in: root) == root.id ? root : root.groups[0]
        group.entries.append(KPEntry(title: title))
        let changed = try KDBXWriter.write(rootGroup: root, meta: parsed.meta, compositeKey: key, header: parsed.header,
                                           sessionKey: sessionKey, kdfPolicy: .mainApp)
        _ = try await service.provider.upload(accountId: service.accountID, fileId: service.fileID, data: changed,
                                              expectedRev: revision, progress: { _ in })
    }

    private func bytesOnService() async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await service.provider.download(accountId: service.accountID, fileId: service.fileID, to: url, progress: { _ in })
        return try Data(contentsOf: url)
    }

    // MARK: Results

    var openTitles: Set<String> { Set(session.rootGroup?.allEntries.map(\.title) ?? []) }
    func serviceTitles() async throws -> Set<String> { try titles(in: await bytesOnService()) }
    func deviceTitles() throws -> Set<String> {
        let reference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == id })
        return try titles(in: Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)))
    }

    private func titles(in data: Data) throws -> Set<String> {
        let parsed = try KDBXParser.parseWithMeta(data: data, password: Self.password, sessionKey: SymmetricKey(size: .bits256))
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
        let onService = try await serviceTitles()
        XCTAssertTrue(onService.contains(title), "\(name): '\(title)' did not reach the service")
    }

    /// The bundled database with a light key derivation: each run opens and writes it several times.
    static func quickToOpenDatabase() throws -> Data {
        let bundle = Bundle(for: CloudTestDevice.self)
        let key = try KDBXTestFixture.test.compositeKey(in: bundle)
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: KDBXTestFixture.test.data(in: bundle), compositeKey: key, sessionKey: sessionKey)
        var header = parsed.header
        header.kdfParameters["I"] = .uint64(1)
        header.kdfParameters["M"] = .uint64(1024 * 1024)
        return try KDBXWriter.write(rootGroup: parsed.rootGroup, meta: parsed.meta, compositeKey: key, header: header,
                                    sessionKey: sessionKey, kdfPolicy: .mainApp)
    }
}

/// Work parked at a gate.
struct Held<Value: Sendable> {
    let task: Task<Value, Never>
    let gate: SaveGate

    func release() async -> Value {
        await gate.open()
        return await task.value
    }
}

/// Parks the open's cloud read at one moment.
private final class ReadHold: @unchecked Sendable {
    private let lock = NSLock()
    private var held: (moment: CloudTestDevice.Moment, gate: SaveGate)?

    func hold(_ moment: CloudTestDevice.Moment, on gate: SaveGate) { lock.withLock { held = (moment, gate) } }

    func pass(_ moment: CloudTestDevice.Moment) async {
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
