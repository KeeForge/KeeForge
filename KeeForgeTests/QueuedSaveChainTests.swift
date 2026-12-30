import XCTest
@testable import KeeForge

/// Several saves queued for one cloud database: only the newest is sent, and nothing older may follow it.
@MainActor
final class QueuedSaveChainTests: XCTestCase {
    override func setUp() async throws { try await super.setUp(); clear() }
    override func tearDown() async throws { clear(); try await super.tearDown() }
    private func clear() {
        DatabaseListStore.clearAll()
        try? PendingUploadQueue.clearAll()
    }

    private struct Chain {
        let id: UUID
        let saves: [CloudJournalTestContext]
        var newest: CloudJournalTestContext { saves[saves.count - 1] }
        var reference: DatabaseReference {
            get throws { try XCTUnwrap(DatabaseListStore.readDatabasesStrict().first { $0.id == id }) }
        }
        var journal: [PendingUploadQueue.StoredMarker] {
            get throws { try PendingUploadQueue.readJournal(for: id) }
        }
    }

    private static let original = Data("version-0".utf8)

    private func queueSaves(_ count: Int, provider: CloudProviderKind = .webDAV) throws -> Chain {
        let file = CloudFile(id: "/chain.kdbx", name: "chain.kdbx", path: "/chain.kdbx", isFolder: false, modifiedDate: nil, size: nil)
        let id = try DatabaseListStore.addCloud(provider: provider.rawValue, accountId: "account", file: file).id
        var saves: [CloudJournalTestContext] = []
        for version in 1...count {
            let current = try XCTUnwrap(DatabaseListStore.readDatabasesStrict().first { $0.id == id })
            saves.append(try CloudJournalTestContext(reference: current, base: Data("version-\(version - 1)".utf8),
                                                     payload: Data("version-\(version)".utf8)))
        }
        let chain = Chain(id: id, saves: saves)
        XCTAssertEqual(try chain.journal.map(\.marker.predecessorOperationID), [nil] + saves.dropLast().map { $0.stored.id })
        return chain
    }

    @discardableResult
    private func drain(_ chain: Chain, _ transport: CloudJournalTransport) async -> PendingUploadDrainer.DrainOutcome {
        let saver = chain.newest.environment(transport: transport)
        return await PendingUploadDrainer(environment: chain.newest.drainerEnvironment(saver: saver)).drain(databaseId: chain.id)
    }

    func testOnlyTheNewestOfSeveralSavesIsSent() async throws {
        let chain = try queueSaves(4)
        let transport = CloudJournalTransport(remote: Self.original)
        let outcome = await drain(chain, transport)
        XCTAssertEqual(transport.effects.uploads.map(\.bytes), [chain.newest.payload])
        XCTAssertEqual(transport.effects.metadataCalls, 1)
        XCTAssertEqual(outcome.drainedDatabaseIDs, [chain.id])
        XCTAssertTrue(try chain.journal.isEmpty)
        XCTAssertEqual(try Data(contentsOf: chain.newest.cacheURL), chain.newest.payload)
        XCTAssertEqual(try chain.reference.cloudSyncMetadata?.remoteRev, "rev-2")
        XCTAssertNotNil(try chain.reference.cloudSyncMetadata?.lastSyncedAt)
    }

    func testASaveMadeDuringTheUploadIsSentNextOverTheNewFile() async throws {
        let chain = try queueSaves(2)
        let base = chain.newest.payload
        let later = Data("version-3".utf8)
        let id = chain.id
        let first = CloudJournalTransport(remote: Self.original, beforeUpload: {
            let current = try XCTUnwrap(DatabaseListStore.readDatabasesStrict().first { $0.id == id })
            try PendingUploadQueue.withCommitLock(for: id) {
                let cache = DatabaseListStore.cacheLocation(for: current)
                let prepared = try PendingUploadQueue.prepare(reference: current, currentData: base, intendedData: later, cacheURL: cache,
                    liveAttempts: { _ in CloudDatabaseSaver.LiveUploads.shared.attempts(database: id) })
                _ = try PendingUploadQueue.install(prepared, sha512: FileDigest.sha512(later)) {
                    try later.write(to: cache)
                    return .replaced()
                }
            }
        })
        _ = try await CloudDatabaseSaver.deliver(chain.newest.stored, reference: chain.reference,
                                                 environment: chain.newest.environment(transport: first))
        XCTAssertEqual(first.effects.uploads.map(\.bytes), [base])
        let left = try chain.journal
        XCTAssertEqual(left.map(\.marker.remoteBaseSHA512), [FileDigest.sha512(base)])
        let second = CloudJournalTransport(remote: base)
        await drain(chain, second)
        XCTAssertEqual(second.effects.uploads.map(\.bytes), [later])
        XCTAssertTrue(try chain.journal.isEmpty)
    }

    func testOlderSavesAreNotSentAfterAnInterruptionBetweenConfirmationAndCleanup() async throws {
        let chain = try queueSaves(3)
        var newest = try PendingUploadQueue.record(.dispatched(attempt: UUID(), expectedRevision: "rev-1"), on: chain.newest.stored)
        newest = try PendingUploadQueue.record(.acknowledged(.init(revision: "rev-2", contentHash: nil, date: .now)), on: newest)
        // The cleanup got as far as the oldest save.
        XCTAssertTrue(try PendingUploadQueue.dropIfUnchanged(chain.saves[0].stored))
        let transport = CloudJournalTransport(remote: chain.newest.payload, revision: "rev-2")
        await drain(chain, transport)
        XCTAssertEqual(transport.effects.uploads, [])
        XCTAssertTrue(try chain.journal.isEmpty)
        XCTAssertEqual(try chain.reference.cloudSyncMetadata?.remoteRev, "rev-2")
    }

    func testAnUnknownOutcomeHoldsTheWholeChain() async throws {
        let chain = try queueSaves(3)
        await drain(chain, CloudJournalTransport(remote: Self.original, uploadError: .networkUnavailable))
        XCTAssertEqual(try chain.journal.map(\.marker.state), [.ready, .ready, .unresolved])
        XCTAssertTrue(try chain.journal.allSatisfy { $0.marker.isConflicted })
        let retry = CloudJournalTransport(remote: Self.original)
        await drain(chain, retry)
        XCTAssertEqual(retry.effects.uploads, [])
        let discarded = await CloudSyncCoordinator.discardConflictedPendingUploads(for: try chain.reference)
        XCTAssertEqual(discarded, 3)
        XCTAssertTrue(try chain.journal.isEmpty)
    }

    func testAChangedCloudFileHoldsTheWholeChainOnEveryProvider() async throws {
        for provider in [CloudProviderKind.webDAV, .googleDrive] {
            clear()
            let chain = try queueSaves(3, provider: provider)
            let transport = CloudJournalTransport(remote: Data("somebody else's save".utf8), revision: "rev-9")
            await drain(chain, transport)
            await drain(chain, transport)
            XCTAssertEqual(transport.effects.uploads, [], "\(provider)")
            XCTAssertTrue(try chain.journal.allSatisfy { $0.marker.isConflicted }, "\(provider)")
            let discarded = await CloudSyncCoordinator.discardConflictedPendingUploads(for: try chain.reference)
            XCTAssertEqual(discarded, 3, "\(provider)")
        }
    }

    func testARejectedUploadIsSentAgainAsTheNewest() async throws {
        let chain = try queueSaves(2)
        var saver = chain.newest.environment(transport: CloudJournalTransport(remote: Self.original))
        saver.upload = { _, _, _, _ in throw CloudUploadFailure(underlying: .networkUnavailable, outcome: .rejected) }
        await PendingUploadDrainer(environment: chain.newest.drainerEnvironment(saver: saver)).drain(databaseId: chain.id)
        XCTAssertEqual(try chain.journal.map(\.marker.state), [.ready, .ready])
        let retry = CloudJournalTransport(remote: Self.original)
        await drain(chain, retry)
        XCTAssertEqual(retry.effects.uploads.map(\.bytes), [chain.newest.payload])
        XCTAssertTrue(try chain.journal.isEmpty)
    }

    func testAChainThatMayNotBeSkippedIsSentInOrder() throws {
        let chain = try queueSaves(3)
        let journal = try chain.journal
        XCTAssertEqual(CloudJournalDecision.supersededSaves(by: journal[2], in: journal).map(\.id), journal.prefix(2).map(\.id))
        XCTAssertEqual(CloudJournalDecision.supersededSaves(by: journal[1], in: journal).map(\.id), [journal[0].id])
        let changes: [(String, (inout PendingUploadQueue.Marker) -> Void)] = [
            ("held", { $0.isConflicted = true }),
            ("prepared", { $0.isPayloadFinalized = false }),
            ("sending", { $0.uploadAttemptID = UUID(); $0.attemptIsFenced = false }),
            ("another cloud file, as 1.24.0 left it", { $0.remoteBaseSHA512 = Data([1]) }),
            ("another key", { $0.keyEpoch = UUID() }),
            ("other content", { $0.intendedPayloadSHA512 = Data([1]) }),
        ]
        for (name, change) in changes {
            for index in 0...1 {
                var altered = journal
                change(&altered[index].marker)
                XCTAssertEqual(CloudJournalDecision.supersededSaves(by: altered[2], in: altered).map(\.id), [], "\(name) at \(index)")
            }
        }
    }
}
