import Foundation
import XCTest
@testable import KeeForge

final class PendingUploadQueueTests: XCTestCase {
    private var containerURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        containerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingUploadQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: containerURL)
        containerURL = nil
        try super.tearDownWithError()
    }

    func test_creationJournalRoundTripAndLostCAS() throws {
        let environment = makeEnvironment()
        let reference = DatabaseReference(id: UUID(), nickname: nil, filename: "vault.kdbx", bookmarkData: nil,
            keyFileBookmarkData: Data([7]), keyFileFilename: "key", isQuickLaunch: false, lastOpenedAt: nil,
            addedAt: .now, colorTag: nil, legacyKeychainFilename: nil)
        let payload = Data("encrypted".utf8)
        let prepared = try PendingUploadQueue.prepareCreation(operationID: UUID(), provider: "webdav", accountID: "account",
            target: "/vault.kdbx", payload: payload, referenceTemplate: reference, isConflictCopy: false, environment: environment)
        XCTAssertEqual(try PendingUploadQueue.listCreations(environment: environment).first?.intent, prepared.intent)
        XCTAssertEqual(try PendingUploadQueue.readCreationPayload(prepared, environment: environment), payload)
        XCTAssertThrowsError(try PendingUploadQueue.prepareCreation(operationID: UUID(), provider: "webdav", accountID: "account",
            target: "/vault.kdbx", payload: payload, referenceTemplate: reference, isConflictCopy: false, environment: environment))
        let attempting = try PendingUploadQueue.transitionCreation(prepared, to: .attempting, environment: environment)
        XCTAssertThrowsError(try PendingUploadQueue.transitionCreation(prepared, to: .attempting, environment: environment))
        var receipt = reference
        receipt.source = .cloud(CloudSyncMetadata(provider: "webdav", accountId: "account", fileId: "created-id", displayPath: "/vault.kdbx",
            remoteContentHash: nil, remoteModifiedAt: nil, lastSyncedAt: nil, lastSyncIssue: nil))
        receipt.updateCloudSyncMetadata { $0.localHeadOperationID = prepared.intent.operationID }
        let confirmed = try PendingUploadQueue.transitionCreation(attempting, to: .confirmed, receipt: receipt, environment: environment)
        let completed = try PendingUploadQueue.transitionCreation(confirmed, to: .completed, environment: environment)
        XCTAssertEqual(completed.intent.receipt, receipt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: PendingUploadQueue.creationPayloadURL(prepared.intent.operationID, environment).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: PendingUploadQueue.creationStageURL(prepared.intent.operationID, environment).path))
        XCTAssertEqual(try PendingUploadQueue.listCreations(environment: environment).first?.intent.phase, .completed)
        XCTAssertThrowsError(try PendingUploadQueue.prepareCreation(operationID: prepared.intent.operationID, provider: "webdav", accountID: "account",
            target: "/vault.kdbx", payload: payload, referenceTemplate: reference, isConflictCopy: false, environment: environment))
        try payload.write(to: PendingUploadQueue.creationPayloadURL(prepared.intent.operationID, environment))
        try payload.write(to: PendingUploadQueue.creationStageURL(prepared.intent.operationID, environment))
        let unfinished = try PendingUploadQueue.prepareCreation(operationID: UUID(), provider: "webdav", accountID: "account",
            target: "/other.kdbx", payload: payload, referenceTemplate: reference, isConflictCopy: false, environment: environment)
        var failingEnvironment = environment
        failingEnvironment.writeMarkerAtomically = { _, _ in throw CocoaError(.fileWriteUnknown) }
        XCTAssertThrowsError(try PendingUploadQueue.cleanCompletedCreationPayloads(environment: failingEnvironment))
        XCTAssertEqual(try Data(contentsOf: PendingUploadQueue.creationPayloadURL(prepared.intent.operationID, environment)), payload)
        XCTAssertEqual(try Data(contentsOf: PendingUploadQueue.creationStageURL(prepared.intent.operationID, environment)), payload)
        try PendingUploadQueue.cleanCompletedCreationPayloads(environment: environment)
        XCTAssertFalse(FileManager.default.fileExists(atPath: PendingUploadQueue.creationPayloadURL(prepared.intent.operationID, environment).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: PendingUploadQueue.creationStageURL(prepared.intent.operationID, environment).path))
        XCTAssertEqual(try PendingUploadQueue.readCreationPayload(unfinished, environment: environment), payload)
    }

    func test_creationCannotPrepareWhenPayloadWriteFails() throws {
        let environment = makeEnvironment(writeMarkerAtomically: { _, _ in throw CocoaError(.fileWriteUnknown) })
        let reference = DatabaseReference(id: UUID(), nickname: nil, filename: "vault.kdbx", bookmarkData: nil,
            keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil,
            addedAt: .now, colorTag: nil, legacyKeychainFilename: nil)
        XCTAssertThrowsError(try PendingUploadQueue.prepareCreation(operationID: UUID(), provider: "webdav", accountID: "account",
            target: "/vault", payload: Data([1]), referenceTemplate: reference, isConflictCopy: false, environment: environment))
        XCTAssertTrue(try PendingUploadQueue.listCreations(environment: environment).isEmpty)
    }

    func test_creationJournalRejectsUnknownVersionAndMissingPayloadBeforeAttempt() throws {
        let environment = makeEnvironment()
        let reference = DatabaseReference(id: UUID(), nickname: nil, filename: "vault.kdbx", bookmarkData: nil,
            keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil,
            addedAt: .now, colorTag: nil, legacyKeychainFilename: nil)
        let prepared = try PendingUploadQueue.prepareCreation(operationID: UUID(), provider: "webdav", accountID: "account",
            target: "/vault", payload: Data([1]), referenceTemplate: reference, isConflictCopy: false, environment: environment)
        let directory = containerURL.appendingPathComponent("cloud-creation-journal")
        try FileManager.default.removeItem(at: directory.appendingPathComponent(prepared.intent.operationID.uuidString + ".kdbx"))
        XCTAssertThrowsError(try PendingUploadQueue.transitionCreation(prepared, to: .attempting, environment: environment))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: prepared.serialized) as? [String: Any])
        json["version"] = 999
        try JSONSerialization.data(withJSONObject: json).write(to: directory.appendingPathComponent(prepared.intent.operationID.uuidString + ".creation"))
        XCTAssertThrowsError(try PendingUploadQueue.listCreations(environment: environment))
        json["version"] = false
        try JSONSerialization.data(withJSONObject: json).write(to: directory.appendingPathComponent(prepared.intent.operationID.uuidString + ".creation"))
        XCTAssertThrowsError(try PendingUploadQueue.listCreations(environment: environment))
    }

    func test_publishedLegacyFinalizationPhasesNeverAuthorizeDelivery() throws {
        let id = UUID()
        let bytes = Data("legacy encrypted payload".utf8)
        for phase in [Optional<Bool>.none, false, true] {
            var json: [String: Any] = ["databaseId": id.uuidString, "encryptedBytesCacheURL": "databases/vault.kdbx",
                "openTimeSHA512": FileDigest.sha512(bytes).base64EncodedString(), "generation": 0,
                "createdAt": 100.0, "expectedRev": "rev-A", "baseRev": "rev-A", "isConflicted": true]
            if let phase { json["isPayloadFinalized"] = phase }
            let marker = try JSONDecoder().decode(PendingUploadQueue.Marker.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(marker.isPayloadFinalized, phase)
            XCTAssertNil(marker.binding)
            XCTAssertNil(marker.localCommitBaseline)
            let decision = CloudJournalDecision.delivery(.init(marker: marker, siblings: [], siblingIDs: [],
                epoch: nil, lastMasterKeyChangeAt: nil, payloadMatches: true))
            XCTAssertEqual(decision, phase == true ? .conflict : .retain)
        }
    }

    func test_unboundNewJournalCannotBeAutomaticallyRetired() throws {
        let environment = makeEnvironment()
        var marker = makeMarker()
        marker.journalVersion = 1
        marker.binding = nil
        let stored = try PendingUploadQueue.enqueue(marker, environment: environment)
        XCTAssertFalse(try PendingUploadQueue.dropIfUnchanged(stored, environment: environment))
        XCTAssertEqual(PendingUploadQueue.listMarkers(for: marker.databaseId, environment: environment).first?.id, stored.id)
    }

    func test_bindingRejectsCollidingAccountsAndChangedFactors() throws {
        let metadata = CloudSyncMetadata(provider: "webdav", accountId: "a/b", fileId: "vault", displayPath: "vault",
            remoteContentHash: nil, remoteModifiedAt: nil, lastSyncedAt: nil, lastSyncIssue: nil)
        let original = DatabaseReference(id: UUID(), nickname: nil, filename: "vault.kdbx", bookmarkData: nil,
            keyFileBookmarkData: Data([1, 2]), keyFileFilename: "key", isQuickLaunch: false, lastOpenedAt: nil,
            addedAt: .now, colorTag: nil, legacyKeychainFilename: nil, source: .cloud(metadata))
        let operationID = UUID()
        let binding = try PendingUploadQueue.JournalBinding.capture(reference: original, operationID: operationID)
        let reloaded = try JSONDecoder().decode(PendingUploadQueue.JournalBinding.self, from: JSONEncoder().encode(binding))
        XCTAssertTrue(reloaded.matchesOriginal(reference: original, operationID: operationID))
        var advanced = original
        advanced.updateCloudSyncMetadata { $0.localHeadOperationID = UUID() }
        XCTAssertFalse(reloaded.matchesOriginal(reference: advanced, operationID: operationID))
        var foreign = original
        var foreignMetadata = metadata
        foreignMetadata = CloudSyncMetadata(provider: "webdav", accountId: "a?b", fileId: "vault", displayPath: "vault",
            remoteContentHash: nil, remoteModifiedAt: nil, lastSyncedAt: nil, lastSyncIssue: nil)
        foreign.source = .cloud(foreignMetadata)
        XCTAssertFalse(reloaded.matchesAuthority(reference: foreign, operationID: operationID))
        foreign = original
        foreign.keyFileBookmarkData = Data([2, 1])
        XCTAssertFalse(reloaded.matchesAuthority(reference: foreign, operationID: operationID))
        let transition = try reloaded.authorizingPreferenceChange(from: original, to: foreign, operationID: operationID)
        let restored = try JSONDecoder().decode(PendingUploadQueue.JournalBinding.self, from: JSONEncoder().encode(transition))
        XCTAssertTrue(restored.matchesAuthority(reference: original, operationID: operationID))
        XCTAssertTrue(restored.matchesAuthority(reference: foreign, operationID: operationID))
        let finalized = try restored.finalizingPreferenceChange(reference: foreign, operationID: operationID)
        XCTAssertFalse(finalized.matchesAuthority(reference: original, operationID: operationID))
        XCTAssertTrue(finalized.matchesAuthority(reference: foreign, operationID: operationID))
        let rolledBack = try restored.finalizingPreferenceChange(reference: original, operationID: operationID)
        XCTAssertTrue(rolledBack.matchesAuthority(reference: original, operationID: operationID))
        XCTAssertFalse(rolledBack.matchesAuthority(reference: foreign, operationID: operationID))
        var unrelated = foreign
        unrelated.keyFileBookmarkData = Data([9])
        XCTAssertFalse(restored.matchesAuthority(reference: unrelated, operationID: operationID))
        unrelated = foreign
        unrelated.source = .cloud(foreignMetadata)
        XCTAssertFalse(restored.matchesAuthority(reference: unrelated, operationID: operationID))
        XCTAssertThrowsError(try reloaded.authorizingPreferenceChange(from: original, to: unrelated, operationID: operationID))
        var readOnly = original
        readOnly.isReadOnly = true
        var readOnlyDesired = readOnly
        readOnlyDesired.keyFileBookmarkData = Data([4])
        let readOnlyTransition = try reloaded.authorizingPreferenceChange(from: readOnly, to: readOnlyDesired, operationID: operationID)
        XCTAssertTrue(readOnlyTransition.matchesOrdinaryAuthority(reference: readOnly, operationID: operationID))
        XCTAssertTrue(readOnlyTransition.matchesOrdinaryAuthority(reference: readOnlyDesired, operationID: operationID))
        XCTAssertFalse(reloaded.matchesAuthority(reference: original, operationID: UUID()))
    }

    func test_enqueue_failedMarkerWriteDoesNotNotify() throws {
        let notificationCounter = Counter()
        let environment = makeEnvironment(
            writeMarkerAtomically: { _, _ in throw CocoaError(.fileWriteUnknown) },
            onDarwinNotification: { notificationCounter.increment() }
        )
        let marker = makeMarker()

        XCTAssertThrowsError(try PendingUploadQueue.enqueue(marker, environment: environment)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
        }
        XCTAssertTrue(PendingUploadQueue.listMarkers(for: marker.databaseId, environment: environment).isEmpty)
        XCTAssertEqual(notificationCounter.value, 0)
    }

    func test_liveMarkerWriter_failedRenamePreservesDestinationAndCleansStagingFile() throws {
        let destination = containerURL.appendingPathComponent("occupied.json", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let sentinel = destination.appendingPathComponent("existing-data")
        let originalData = Data("must survive".utf8)
        try originalData.write(to: sentinel)

        XCTAssertThrowsError(
            try PendingUploadQueue.Environment.live.writeMarkerAtomically(Data("new-marker".utf8), destination)
        ) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }

        XCTAssertEqual(try Data(contentsOf: sentinel), originalData)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: containerURL.path), ["occupied.json"])
    }

    func test_listMarkers_returnsAllForGivenDatabase() throws {
        let environment = makeEnvironment()
        let databaseA = UUID()
        let databaseB = UUID()

        _ = try PendingUploadQueue.enqueue(makeMarker(databaseId: databaseA, createdAt: Date(timeIntervalSince1970: 10)), environment: environment)
        _ = try PendingUploadQueue.enqueue(makeMarker(databaseId: databaseA, createdAt: Date(timeIntervalSince1970: 20)), environment: environment)
        _ = try PendingUploadQueue.enqueue(makeMarker(databaseId: databaseA, createdAt: Date(timeIntervalSince1970: 30)), environment: environment)
        _ = try PendingUploadQueue.enqueue(makeMarker(databaseId: databaseB, createdAt: Date(timeIntervalSince1970: 40)), environment: environment)

        XCTAssertEqual(PendingUploadQueue.listMarkers(for: databaseA, environment: environment).count, 3)
        XCTAssertEqual(PendingUploadQueue.listMarkers(for: databaseB, environment: environment).count, 1)
        XCTAssertEqual(PendingUploadQueue.listMarkers(environment: environment).count, 4)
    }

    /// Known difference (docs/save-state-machine.md, bug 6): the lenient list skips a record that stops the strict read.
    func test_undecodableMarker_isSkippedByTheListButStopsTheJournalRead() throws {
        let environment = makeEnvironment()
        let stored = try PendingUploadQueue.enqueue(makeMarker(), environment: environment)
        let unreadable = stored.fileURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".json")
        try Data("{".utf8).write(to: unreadable)

        XCTAssertEqual(PendingUploadQueue.listMarkers(for: stored.marker.databaseId, environment: environment).map(\.id), [stored.id])
        XCTAssertThrowsError(try PendingUploadQueue.readJournal(for: stored.marker.databaseId, environment: environment))
    }

    func test_drop_removesMarker_fromDisk() throws {
        let environment = makeEnvironment()
        let storedMarker = try PendingUploadQueue.enqueue(makeMarker(), environment: environment)

        try PendingUploadQueue.drop(storedMarker, environment: environment)

        XCTAssertFalse(FileManager.default.fileExists(atPath: storedMarker.fileURL.path))
        XCTAssertTrue(PendingUploadQueue.listMarkers(for: storedMarker.marker.databaseId, environment: environment).isEmpty)
    }

    func test_dropIfUnchanged_preservesAMarkerFinalizedAfterTheSnapshot() throws {
        let environment = makeEnvironment()
        var provisional = makeMarker()
        provisional.isPayloadFinalized = false
        let snapshot = try PendingUploadQueue.enqueue(provisional, environment: environment)

        var finalized = snapshot
        finalized.marker.openTimeSHA512 = Data("saved-payload-sha".utf8)
        finalized.marker.isPayloadFinalized = true
        finalized = try PendingUploadQueue.update(finalized, environment: environment)

        XCTAssertFalse(try PendingUploadQueue.dropIfUnchanged(snapshot, environment: environment))
        XCTAssertEqual(
            PendingUploadQueue.listMarkers(for: snapshot.marker.databaseId, environment: environment).first?.marker,
            finalized.marker
        )
        XCTAssertTrue(try PendingUploadQueue.dropIfUnchanged(finalized, environment: environment))
        XCTAssertTrue(PendingUploadQueue.listMarkers(for: snapshot.marker.databaseId, environment: environment).isEmpty)
    }

    func test_update_rejectsAStaleGenerationInsteadOfOverwritingNewerMarkerData() throws {
        let environment = makeEnvironment()
        let original = try PendingUploadQueue.enqueue(makeMarker(), environment: environment)
        var firstUpdate = original
        firstUpdate.marker.isConflicted = true
        let current = try PendingUploadQueue.update(firstUpdate, environment: environment)

        var staleUpdate = original
        staleUpdate.marker.openTimeSHA512 = Data("different-payload".utf8)
        XCTAssertThrowsError(try PendingUploadQueue.update(staleUpdate, environment: environment)) { error in
            XCTAssertEqual(error as? PendingUploadQueue.UpdateError, .markerChanged)
        }
        XCTAssertEqual(
            PendingUploadQueue.listMarkers(for: original.marker.databaseId, environment: environment).first?.marker,
            current.marker
        )
    }

    /// The drainer can run between the AutoFill cache write and finalization:
    /// it sees the new cache against the provisional base hash and flags the
    /// marker conflicted, bumping its generation. Finalization must still land
    /// on that marker — a generation-checked `update` failed here and left the
    /// provisional marker behind, which blocks every later recovery lookup.
    func test_finalize_afterADrainerFlaggedTheProvisionalMarker_finalizesThatMarker() throws {
        let environment = makeEnvironment()
        var provisional = makeMarker(openTimeSHA512: Data("base-sha".utf8))
        provisional.isPayloadFinalized = false
        let extensionSnapshot = try PendingUploadQueue.enqueue(provisional, environment: environment)

        var drainerSnapshot = extensionSnapshot
        drainerSnapshot.marker.isConflicted = true
        drainerSnapshot.marker.expectedRev = "rev-2"
        _ = try PendingUploadQueue.update(drainerSnapshot, environment: environment)

        var saved = extensionSnapshot
        saved.marker.openTimeSHA512 = Data("payload-sha".utf8)
        saved.marker.isPayloadFinalized = true
        XCTAssertThrowsError(try PendingUploadQueue.update(saved, environment: environment)) { error in
            XCTAssertEqual(error as? PendingUploadQueue.UpdateError, .markerChanged)
        }
        let finalized = try PendingUploadQueue.finalize(saved, environment: environment)

        let markers = PendingUploadQueue.listMarkers(for: provisional.databaseId, environment: environment)
        XCTAssertEqual(markers.map(\.id), [extensionSnapshot.id])
        XCTAssertEqual(markers.first?.marker, finalized.marker)
        XCTAssertEqual(finalized.marker.openTimeSHA512, Data("payload-sha".utf8))
        XCTAssertEqual(finalized.marker.isPayloadFinalized, true)
        XCTAssertFalse(finalized.marker.isConflicted)
        XCTAssertEqual(finalized.marker.expectedRev, "rev-2", "The drainer's rebase must survive finalization")
        XCTAssertEqual(finalized.marker.generation, 2)
    }

    func test_finalize_afterDrop_throwsInsteadOfRecreatingTheMarker() throws {
        let environment = makeEnvironment()
        var provisional = makeMarker()
        provisional.isPayloadFinalized = false
        let storedMarker = try PendingUploadQueue.enqueue(provisional, environment: environment)
        XCTAssertTrue(try PendingUploadQueue.dropIfUnchanged(storedMarker, environment: environment))

        XCTAssertThrowsError(try PendingUploadQueue.finalize(storedMarker, environment: environment)) { error in
            XCTAssertEqual(error as? PendingUploadQueue.UpdateError, .markerNoLongerExists)
        }
        XCTAssertTrue(PendingUploadQueue.listMarkers(for: provisional.databaseId, environment: environment).isEmpty)
    }

    func test_markerLocks_leaveOneLockFilePerDatabaseAfterMarkersAreDropped() throws {
        let environment = makeEnvironment()
        let databaseId = UUID()
        var storedMarkers = try (0..<3).map { _ in
            try PendingUploadQueue.enqueue(makeMarker(databaseId: databaseId), environment: environment)
        }
        storedMarkers[0] = try PendingUploadQueue.markConflicted(storedMarkers[0], environment: environment)

        for storedMarker in storedMarkers {
            XCTAssertTrue(try PendingUploadQueue.dropIfUnchanged(storedMarker, environment: environment))
        }

        let directoryURL = storedMarkers[0].fileURL.deletingLastPathComponent()
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directoryURL.path),
            [PendingUploadQueue.markerLockFileName]
        )
    }

    func test_update_afterDrop_doesNotResurrectMarker() throws {
        // Models a concurrent drain that already dropped the marker: a late
        // `update`/`markConflicted` must fail rather than recreate the file and
        // leave a phantom pending upload behind.
        let environment = makeEnvironment()
        let storedMarker = try PendingUploadQueue.enqueue(makeMarker(), environment: environment)

        try PendingUploadQueue.drop(storedMarker, environment: environment)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storedMarker.fileURL.path))

        var stale = storedMarker
        stale.marker.isConflicted = true

        XCTAssertThrowsError(try PendingUploadQueue.update(stale, environment: environment)) { error in
            XCTAssertEqual(error as? PendingUploadQueue.UpdateError, .markerNoLongerExists)
        }
        XCTAssertThrowsError(
            try PendingUploadQueue.markConflicted(stale, environment: environment)
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: storedMarker.fileURL.path))
        XCTAssertTrue(
            PendingUploadQueue.listMarkers(for: storedMarker.marker.databaseId, environment: environment).isEmpty
        )
    }

    func test_markConflicted_persistsAcrossRestart() throws {
        let environment = makeEnvironment()
        let storedMarker = try PendingUploadQueue.enqueue(makeMarker(), environment: environment)

        _ = try PendingUploadQueue.markConflicted(storedMarker, environment: environment)

        let reloadedMarker = try XCTUnwrap(
            PendingUploadQueue.listMarkers(for: storedMarker.marker.databaseId, environment: environment).first
        )
        XCTAssertTrue(reloadedMarker.marker.isConflicted)
    }

    func test_markerCodableRoundTrip() throws {
        let environment = makeEnvironment()
        let marker = makeMarker(isConflicted: true, baseRev: "rev-1")

        let encoded = try environment.encodeMarker(marker)
        let decoded = try environment.decodeMarker(encoded)

        XCTAssertEqual(decoded, marker)
        XCTAssertEqual(decoded.baseRev, "rev-1")
    }

    func test_markerDecodesLegacyJSONWithoutBaseRevOrIsConflicted() throws {
        // Markers persisted before `baseRev` and `isConflicted` existed must
        // keep decoding. `baseRev` decodes as nil (the drainer never
        // auto-rebases those), and the retired `lastSyncError` string is
        // ignored, leaving `isConflicted` false so the next drain re-derives
        // the verdict from its own gates.
        let databaseId = UUID()
        let legacyJSON = """
        {
          "databaseId" : "\(databaseId.uuidString)",
          "encryptedBytesCacheURL" : "cloud-cache/\(databaseId.uuidString).kdbx",
          "openTimeSHA512" : "\(Data("open-sha".utf8).base64EncodedString())",
          "expectedRev" : "rev-1",
          "createdAt" : 1000,
          "lastSyncError" : "Needs attention"
        }
        """

        let decoded = try JSONDecoder().decode(
            PendingUploadQueue.Marker.self,
            from: Data(legacyJSON.utf8)
        )

        XCTAssertEqual(decoded.databaseId, databaseId)
        XCTAssertEqual(decoded.openTimeSHA512, Data("open-sha".utf8))
        XCTAssertEqual(decoded.expectedRev, "rev-1")
        XCTAssertFalse(decoded.isConflicted)
        XCTAssertNil(decoded.baseRev)
        XCTAssertNil(decoded.isPayloadFinalized, "v1.16.0 wrote provisional markers in this shape too")
        XCTAssertEqual(decoded.generation, 0)
        let reencoded = try JSONSerialization.jsonObject(with: makeEnvironment().encodeMarker(decoded)) as? [String: Any]
        XCTAssertNil(reencoded?["isPayloadFinalized"], "Re-persisting must not turn an unproven marker into a finalized one")
    }

    func test_enqueue_withoutNotifying_postsNoDarwinNotification_untilExplicitPost() throws {
        let notificationCounter = Counter()
        let environment = makeEnvironment(onDarwinNotification: { notificationCounter.increment() })

        _ = try PendingUploadQueue.enqueue(makeMarker(), notifying: false, environment: environment)
        XCTAssertEqual(notificationCounter.value, 0)

        PendingUploadQueue.postEnqueuedNotification(environment: environment)
        XCTAssertEqual(notificationCounter.value, 1)

        _ = try PendingUploadQueue.enqueue(makeMarker(), environment: environment)
        XCTAssertEqual(notificationCounter.value, 2)
    }

    func test_dropMarkersWithPayloadSHA_dropsFinalizedMatchesIncludingConflicted_keepsOthersExcludedAndUnproven() throws {
        let environment = makeEnvironment()
        let databaseId = UUID()
        let supersededSHA = Data("base-sha".utf8)

        var superseded = try PendingUploadQueue.enqueue(
            makeMarker(databaseId: databaseId, createdAt: Date(timeIntervalSince1970: 10), openTimeSHA512: supersededSHA),
            environment: environment
        )
        // A conflicted marker with the same recorded payload is equally
        // superseded — the SHA equality is the proof the conflict was spurious.
        var conflicted = try PendingUploadQueue.enqueue(
            makeMarker(
                databaseId: databaseId,
                createdAt: Date(timeIntervalSince1970: 20),
                isConflicted: true,
                openTimeSHA512: supersededSHA
            ),
            environment: environment
        )
        let metadata = CloudSyncMetadata(provider: "webdav", accountId: "account", fileId: "vault", displayPath: "vault",
            remoteContentHash: nil, remoteModifiedAt: nil, lastSyncedAt: nil, lastSyncIssue: nil)
        let reference = DatabaseReference(id: databaseId, nickname: nil, filename: "vault.kdbx", bookmarkData: nil,
            keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil, addedAt: .now,
            colorTag: nil, legacyKeychainFilename: nil, source: .cloud(metadata))
        superseded.marker.binding = try PendingUploadQueue.JournalBinding.capture(reference: reference, operationID: superseded.id)
        conflicted.marker.binding = try PendingUploadQueue.JournalBinding.capture(reference: reference, operationID: conflicted.id)
        superseded = try PendingUploadQueue.update(superseded, environment: environment)
        conflicted = try PendingUploadQueue.update(conflicted, environment: environment)
        let differentPayload = try PendingUploadQueue.enqueue(
            makeMarker(databaseId: databaseId, createdAt: Date(timeIntervalSince1970: 30), openTimeSHA512: Data("other-sha".utf8)),
            environment: environment
        )
        let newMarker = try PendingUploadQueue.enqueue(
            makeMarker(databaseId: databaseId, createdAt: Date(timeIntervalSince1970: 40), openTimeSHA512: supersededSHA),
            environment: environment
        )
        let otherDatabase = try PendingUploadQueue.enqueue(
            makeMarker(createdAt: Date(timeIntervalSince1970: 50), openTimeSHA512: supersededSHA),
            environment: environment
        )
        // An unproven marker's hash may be the base its AutoFill save started
        // from; a save on that base does not contain the change.
        var provisionalMarker = makeMarker(databaseId: databaseId, createdAt: Date(timeIntervalSince1970: 60), isConflicted: true, openTimeSHA512: supersededSHA)
        provisionalMarker.isPayloadFinalized = false
        let provisional = try PendingUploadQueue.enqueue(provisionalMarker, environment: environment)
        var legacyMarker = makeMarker(databaseId: databaseId, createdAt: Date(timeIntervalSince1970: 70), isConflicted: true, openTimeSHA512: supersededSHA)
        legacyMarker.isPayloadFinalized = nil
        let legacy = try PendingUploadQueue.enqueue(legacyMarker, environment: environment)

        PendingUploadQueue.dropMarkers(
            withPayloadSHA512: supersededSHA,
            for: databaseId,
            excluding: newMarker.id,
            environment: environment
        )

        let remainingIDs = Set(PendingUploadQueue.listMarkers(environment: environment).map(\.id))
        XCTAssertFalse(remainingIDs.contains(superseded.id))
        XCTAssertFalse(remainingIDs.contains(conflicted.id))
        XCTAssertTrue(remainingIDs.contains(differentPayload.id))
        XCTAssertTrue(remainingIDs.contains(newMarker.id))
        XCTAssertTrue(remainingIDs.contains(otherDatabase.id))
        XCTAssertTrue(remainingIDs.contains(provisional.id))
        XCTAssertTrue(remainingIDs.contains(legacy.id))
    }

    func test_attemptLease_readsLiveOnlyWhileItsSenderHoldsIt() throws {
        let environment = makeEnvironment()
        let held = UUID()
        let unknown = UUID()
        let lease = try XCTUnwrap(PendingUploadQueue.acquireAttemptLease(held, environment: environment))

        XCTAssertEqual(PendingUploadQueue.leasedAttempts([held, unknown], environment: environment), [held])
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([held], environment: environment), [held], "A probe leaves the lease held")
        XCTAssertNil(PendingUploadQueue.acquireAttemptLease(held, environment: environment), "An attempt has a single lease")
        XCTAssertFalse(FileManager.default.fileExists(atPath: attemptLeaseURL(unknown).path), "A probe never creates a lease")

        lease.release()
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([held], environment: environment), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: attemptLeaseURL(held).path))
    }

    /// A dead sender's descriptor is closed by the kernel and its file stays; a concurrent probe's shared lock is no holder.
    func test_attemptLease_leftByADeadSenderOrLockedOnlyByAProbe_readsNotLive() throws {
        let environment = makeEnvironment()
        let attempt = UUID()
        let url = attemptLeaseURL(attempt)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sender = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertEqual(flock(sender, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([attempt], environment: environment), [attempt])

        close(sender)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([attempt], environment: environment), [])

        let prober = open(url.path, O_RDONLY)
        defer { close(prober) }
        XCTAssertEqual(flock(prober, LOCK_SH | LOCK_NB), 0)
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([attempt], environment: environment), [])
    }

    func test_sweepAttemptLeases_removesOnlyAttemptLeasesNotHeldHere() throws {
        let environment = makeEnvironment()
        let kept = try XCTUnwrap(PendingUploadQueue.acquireAttemptLease(UUID(), environment: environment))
        defer { kept.release() }
        let stale = attemptLeaseURL(UUID())
        XCTAssertTrue(FileManager.default.createFile(atPath: stale.path, contents: nil))
        let commitLock = stale.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".commit.lock")
        XCTAssertTrue(FileManager.default.createFile(atPath: commitLock.path, contents: nil))

        PendingUploadQueue.sweepAttemptLeases(keeping: [kept.attemptID], environment: environment)

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: commitLock.path))
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([kept.attemptID], environment: environment), [kept.attemptID])
    }

    /// Running out of background time drops the lease first; the attempt is still being sent and stays registered.
    @MainActor
    func test_liveUploads_dropsALeaseWhenItsBackgroundTimeEndsAndLetsGoAfterAnOrdinaryEnd() async throws {
        let environment = makeEnvironment()
        let awake = AwakeRecorder()
        let uploads = CloudDatabaseSaver.LiveUploads(environment: .init(stayAwake: { awake.hold($0) }, queue: environment))
        let database = UUID()
        let expiring = UUID()
        let ending = UUID()
        await uploads.begin(expiring, database: database)
        await uploads.begin(ending, database: database)
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([expiring, ending], environment: environment), [expiring, ending])

        awake.expire(0)
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([expiring, ending], environment: environment), [ending])
        XCTAssertEqual(uploads.attempts(database: database), [expiring, ending])

        let letGo = expectation(description: "The ended attempt lets go of its background time")
        awake.onLetGo = { letGo.fulfill() }
        uploads.end(expiring)
        uploads.end(ending)
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([expiring, ending], environment: environment), [])
        XCTAssertEqual(uploads.attempts(database: database), [])
        await fulfillment(of: [letGo], timeout: 5)
        XCTAssertEqual(awake.letGoCount, 1, "An expired hold was already ended by its expiry")
    }

    @MainActor
    func test_liveUploads_takesNoLeaseWithoutBackgroundTimeOrWhenItEndsBeforeTheLease() async throws {
        let environment = makeEnvironment()
        let database = UUID()
        let refused = CloudDatabaseSaver.LiveUploads(environment: .init(stayAwake: { _ in nil }, queue: environment))
        let unheld = UUID()
        await refused.begin(unheld, database: database)
        XCTAssertEqual(refused.attempts(database: database), [unheld])
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([unheld], environment: environment), [])
        refused.end(unheld)

        let letGo = expectation(description: "A hold that expired before its lease is let go")
        let expired = CloudDatabaseSaver.LiveUploads(environment: .init(stayAwake: { expire in
            expire()
            return { letGo.fulfill() }
        }, queue: environment))
        let late = UUID()
        await expired.begin(late, database: database)
        await fulfillment(of: [letGo], timeout: 5)
        XCTAssertEqual(expired.attempts(database: database), [late])
        XCTAssertEqual(PendingUploadQueue.leasedAttempts([late], environment: environment), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: attemptLeaseURL(late).path))
        expired.end(late)
    }

    private func attemptLeaseURL(_ attempt: UUID) -> URL {
        containerURL.appendingPathComponent("pending-upload-locks", isDirectory: true)
            .appendingPathComponent(attempt.uuidString + PendingUploadQueue.attemptLeaseSuffix)
    }

    @MainActor private final class AwakeRecorder {
        private var expiries: [@Sendable () -> Void] = []
        private(set) var letGoCount = 0
        var onLetGo: () -> Void = {}

        func hold(_ expire: @escaping @Sendable () -> Void) -> (@MainActor @Sendable () -> Void)? {
            expiries.append(expire)
            return { [self] in
                letGoCount += 1
                onLetGo()
            }
        }

        func expire(_ index: Int) { expiries[index]() }
    }

    private func makeEnvironment(
        writeMarkerAtomically: (@Sendable (Data, URL) throws -> Void)? = nil,
        onDarwinNotification: (@Sendable () -> Void)? = nil
    ) -> PendingUploadQueue.Environment {
        let containerURL = self.containerURL!
        return PendingUploadQueue.Environment(
            appGroupContainerURL: { containerURL },
            createDirectory: { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            },
            listDirectory: { url in
                try FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )
            },
            readData: { url in
                try Data(contentsOf: url)
            },
            removeItem: { url in
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            },
            encodeMarker: { marker in
                try JSONEncoder().encode(marker)
            },
            decodeMarker: { data in
                try JSONDecoder().decode(PendingUploadQueue.Marker.self, from: data)
            },
            writeMarkerAtomically: writeMarkerAtomically ?? { data, url in
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url, options: .atomic)
            },
            postDarwinNotification: onDarwinNotification ?? {}
        )
    }

    private func makeMarker(
        databaseId: UUID = UUID(),
        createdAt: Date = Date(timeIntervalSince1970: 1_000),
        expectedRev: String? = "rev-1",
        isConflicted: Bool = false,
        openTimeSHA512: Data = Data("open-sha".utf8),
        baseRev: String? = nil
    ) -> PendingUploadQueue.Marker {
        PendingUploadQueue.Marker(
            databaseId: databaseId,
            encryptedBytesCacheURL: "cloud-cache/\(databaseId.uuidString).kdbx",
            openTimeSHA512: openTimeSHA512,
            expectedRev: expectedRev,
            createdAt: createdAt,
            isConflicted: isConflicted,
            baseRev: baseRev
        )
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func increment() {
            lock.lock()
            storage += 1
            lock.unlock()
        }
    }
}
