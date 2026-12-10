import CryptoKit
import XCTest
import KDBXKit
import KDBXXML
@testable import KeeForge

final class CloudDatabaseSaverTests: XCTestCase {
    private let fixturePassword = "testpassword123"

    func testSaveRejectsInvalidXMLBeforeUploadBackupOrCacheReplacement() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Pending Valid Entry")
        let root = context.draft.rootGroup
        let invalidEntry = KPEntry(title: "Pending Notes", notes: "Example heading\u{0}\r\nExample body")
        root.entries.append(invalidEntry)
        let invalidDraft = DatabaseDraft(rootGroup: root, meta: context.draft.meta, sessionKey: context.draft.writerSessionKey)
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: Int64(context.currentData.count), rev: "rev-A")
            },
            upload: { _, data, expectedRev, _ in
                await recorder.record(data: data, expectedRev: expectedRev)
                return CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: Int64(data.count), rev: "rev-B")
            }
        )
        do {
            _ = try await CloudDatabaseSaver.save(
                draft: invalidDraft, reference: reference, compositeKey: context.compositeKey,
                openTimeSHA512: context.openTimeSHA512, expectedRev: "rev-A", environment: environment
            )
            XCTFail("Invalid XML must not be uploaded")
        } catch {
            XCTAssertEqual(error as? DocumentWriteFailure, DocumentWriteFailure(
                error: .invalidXMLCharacter("\u{0}", at: .init(owner: .entry(invalidEntry.id), part: .field(key: "Notes"))),
                ownerName: "Pending Notes"
            ))
        }
        let uploadCount = await recorder.callCount()
        XCTAssertEqual(uploadCount, 0)
        XCTAssertEqual(try Data(contentsOf: cacheURL), context.currentData)
        XCTAssertTrue(DatabaseListStore.recentBackups(for: reference).isEmpty)
        XCTAssertEqual(DatabaseListStore.databases.first { $0.id == reference.id }?.cloudSyncMetadata, reference.cloudSyncMetadata)
    }

    override func setUp() {
        super.setUp()
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
    }

    override func tearDown() {
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
        super.tearDown()
    }

    func testSaveDuringThisProcessesUploadChainsBehindItAndIsDeliveredAfterIt() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let upload = SaveGate()
        let recorder = UploadRecorder()
        let remote = RemoteRevision("rev-A")
        let environment = makeEnvironment(
            getMetadata: { _ in remote.metadata },
            upload: { _, data, expectedRev, _ in
                await recorder.record(data: data, expectedRev: expectedRev)
                guard await recorder.callCount() == 1 else { return remote.store(data, as: "rev-C") }
                await upload.signalStarted()
                await upload.waitUntilOpen()
                return remote.store(data, as: "rev-B")
            }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        let parent = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let delivery = Task { try await CloudDatabaseSaver.deliver(parent, reference: reference, environment: environment) }
        await upload.waitUntilStarted()

        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Second Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .saved = try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
            openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, environment: environment) else {
            await upload.open()
            return XCTFail("A save behind this process's own upload commits locally")
        }
        let secondPayload = try Data(contentsOf: cacheURL)
        XCTAssertNotEqual(FileDigest.sha512(secondPayload), first.openTimeSHA512)
        let whileSending = try PendingUploadQueue.readJournal(for: reference.id)
        XCTAssertEqual(whileSending.count, 2)
        XCTAssertEqual(whileSending.first?.id, parent.id)
        XCTAssertEqual(whileSending.first.map { CloudJournalDecision.state(of: $0.marker) }, .attempting)
        let child = try XCTUnwrap(whileSending.last)
        XCTAssertEqual(CloudJournalDecision.state(of: child.marker), .ready)
        XCTAssertEqual(child.marker.predecessorOperationID, parent.id)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(child), secondPayload)
        guard case .retained? = try await CloudDatabaseSaver.deliver(child, reference: current, environment: environment) else {
            await upload.open()
            return XCTFail("The child must wait while its parent is being sent")
        }
        let callsWhileSending = await recorder.callCount()
        XCTAssertEqual(callsWhileSending, 1)

        await upload.open()
        guard case .saved? = try await delivery.value else { return XCTFail("Expected the held upload to be delivered") }
        let afterParent = try PendingUploadQueue.readJournal(for: reference.id)
        XCTAssertEqual(afterParent.map(\.id), [child.id])
        XCTAssertEqual(afterParent.first?.marker.expectedRev, "rev-B", "The parent's confirmation hands its revision to the child")
        XCTAssertEqual(try Data(contentsOf: cacheURL), secondPayload)

        let settled = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .saved? = try await deliverQueuedSave(reference: settled, environment: environment) else {
            return XCTFail("Expected the child to be delivered after its parent")
        }
        let calls = await recorder.callCount()
        let last = await recorder.lastCall()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(last?.data, secondPayload)
        XCTAssertEqual(last?.expectedRev, "rev-B")
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        let titles = try Self.entryTitles(in: secondPayload, password: fixturePassword)
        XCTAssertTrue(titles.isSuperset(of: ["First Edit", "Second Edit"]))
    }

    func testSaveBehindAnAttemptNoLiveUploadOwnsStillRequiresRecovery() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let environment = makeEnvironment(
            getMetadata: { _ in throw CloudProviderError.networkUnavailable },
            upload: { _, _, _, _ in throw CloudProviderError.networkUnavailable }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        // An earlier run sent this attempt and ended before any response.
        var uncertain = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        uncertain.marker.uploadAttemptID = UUID()
        uncertain.marker.attemptIsFenced = false
        uncertain = try PendingUploadQueue.update(uncertain)
        XCTAssertEqual(CloudJournalDecision.state(of: uncertain.marker), .attempting)
        let firstPayload = try Data(contentsOf: cacheURL)

        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Second Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        do {
            _ = try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
                openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, environment: environment)
            XCTFail("An uncertain attempt must keep blocking saves")
        } catch {
            XCTAssertTrue(error is CloudSaveRecoveryWarning, "Got \(error)")
        }
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).map(\.id), [uncertain.id])
        XCTAssertEqual(try Data(contentsOf: cacheURL), firstPayload)

        guard case .conflict? = try await CloudDatabaseSaver.deliver(uncertain, reference: current, environment: environment) else {
            return XCTFail("An attempt no live upload owns becomes a conflict the user resolves")
        }
        let unresolved = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(CloudJournalDecision.state(of: unresolved.marker), .unresolved)
        XCTAssertTrue(unresolved.marker.isConflicted)
        XCTAssertEqual(unresolved.marker.uploadAttemptID, uncertain.marker.uploadAttemptID)
        guard case .conflict? = try await CloudDatabaseSaver.deliver(unresolved, reference: current, environment: environment) else {
            return XCTFail("An unresolved attempt is never sent again")
        }
    }

    func testChildOfAnUploadThatEndsUncertainStaysUnresolvedWithItUntilDiscarded() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let upload = SaveGate()
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in CloudFileMetadata(modifiedDate: .now, contentHash: "remote-hash-rev-A", size: 1, rev: "rev-A") },
            upload: { _, data, expectedRev, _ in
                await recorder.record(data: data, expectedRev: expectedRev)
                await upload.signalStarted()
                await upload.waitUntilOpen()
                throw CloudProviderError.networkUnavailable
            }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        let parent = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let delivery = Task { try await CloudDatabaseSaver.deliver(parent, reference: reference, environment: environment) }
        await upload.waitUntilStarted()

        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Second Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .saved = try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
            openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, environment: environment) else {
            await upload.open()
            return XCTFail("A save behind this process's own upload commits locally")
        }
        let childPayload = try Data(contentsOf: cacheURL)
        await upload.open()
        do { _ = try await delivery.value; XCTFail("Expected the lost response to surface") } catch {}

        let journal = try PendingUploadQueue.readJournal(for: reference.id)
        XCTAssertEqual(journal.map(\.id).first, parent.id)
        XCTAssertEqual(journal.first.map { CloudJournalDecision.state(of: $0.marker) }, .unresolved)
        XCTAssertTrue(journal.allSatisfy(\.marker.isConflicted), "The parent and its child become one conflict")
        let child = try XCTUnwrap(journal.last)
        XCTAssertEqual(journal.count, 2)
        XCTAssertEqual(child.marker.predecessorOperationID, parent.id)
        let afterLoss = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .conflict? = try await CloudDatabaseSaver.deliver(try XCTUnwrap(journal.first), reference: afterLoss, environment: environment),
              case .retained? = try await CloudDatabaseSaver.deliver(child, reference: afterLoss, environment: environment) else {
            return XCTFail("Neither the uncertain parent nor its child may be sent")
        }
        let calls = await recorder.callCount()
        XCTAssertEqual(calls, 1, "Nothing is sent twice")
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(child), childPayload, "Cloud Recovery can export the child")
        XCTAssertNoThrow(try PendingUploadQueue.readImmutablePayload(try XCTUnwrap(journal.first)))

        let third = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Third Edit")
        do {
            _ = try await CloudDatabaseSaver.save(draft: third.draft, reference: afterLoss, compositeKey: third.compositeKey,
                openTimeSHA512: third.openTimeSHA512, expectedRev: afterLoss.expectedCloudRevision, environment: environment)
            XCTFail("An attempt that ended uncertain blocks the next save")
        } catch {
            XCTAssertTrue(error is CloudSaveRecoveryWarning, "Got \(error)")
        }
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).map(\.id), journal.map(\.id))
        XCTAssertEqual(try Data(contentsOf: cacheURL), childPayload)

        let parentPayload = try PendingUploadQueue.readImmutablePayload(try XCTUnwrap(journal.first))
        let discarded1 = await CloudSyncCoordinator.discardConflictedPendingUploads(for: afterLoss)
        XCTAssertEqual(discarded1, 2)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(try retainedBackups(for: reference), [parentPayload, childPayload])
        let callsAfterDiscard = await recorder.callCount()
        XCTAssertEqual(callsAfterDiscard, 1, "Discard sends nothing")
    }

    func testUploadWithAnUncertainProviderRejectionEndsUnresolved() async throws {
        // A 412 may answer a PUT URLSession resent after the first copy committed; a later status proves nothing either.
        let failures: [Error] = [
            CloudUploadFailure(underlying: .conflict(remoteRev: "rev-X"), outcome: .uncertain),
            CloudProviderError.serviceUnavailable,
            CloudUploadRecovery.responseLost,
        ]
        for failure in failures {
            DatabaseListStore.clearAll()
            let reference = try makeCloudReference(remoteRev: "rev-A")
            let cacheURL = DatabaseListStore.cacheLocation(for: reference)
            let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Edit")
            let recorder = UploadRecorder()
            let environment = makeEnvironment(
                getMetadata: { _ in CloudFileMetadata(modifiedDate: .now, contentHash: "remote-hash-rev-A", size: 1, rev: "rev-A") },
                upload: { _, data, expectedRev, _ in
                    await recorder.record(data: data, expectedRev: expectedRev)
                    throw failure
                }
            )
            guard case .saved = try await CloudDatabaseSaver.save(draft: context.draft, reference: reference,
                compositeKey: context.compositeKey, openTimeSHA512: context.openTimeSHA512, expectedRev: "rev-A",
                environment: environment) else { return XCTFail("Expected a local commit") }
            let queued = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
            do { _ = try await CloudDatabaseSaver.deliver(queued, reference: reference, environment: environment); XCTFail("\(failure) must surface") }
            catch {}
            let after = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
            XCTAssertEqual(CloudJournalDecision.state(of: after.marker), .unresolved, "\(failure)")
            XCTAssertTrue(after.marker.isConflicted)
            let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            guard case .conflict? = try await CloudDatabaseSaver.deliver(after, reference: current, environment: environment) else {
                return XCTFail("\(failure): an unresolved attempt is never sent again")
            }
            let calls = await recorder.callCount()
            XCTAssertEqual(calls, 1, "\(failure)")
        }
    }

    func testParentProvenRejectedWhileAChildIsChainedIsSentAgainBeforeTheChild() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let upload = SaveGate()
        let recorder = UploadRecorder()
        let remote = RemoteRevision("rev-A")
        let environment = makeEnvironment(
            getMetadata: { _ in remote.metadata },
            upload: { _, data, expectedRev, _ in
                await recorder.record(data: data, expectedRev: expectedRev)
                switch await recorder.callCount() {
                case 1:
                    await upload.signalStarted()
                    await upload.waitUntilOpen()
                    throw CloudUploadFailure(underlying: .rateLimited, outcome: .rejected)
                case 2: return remote.store(data, as: "rev-B")
                default: return remote.store(data, as: "rev-C")
                }
            }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        let parent = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let parentPayload = try PendingUploadQueue.readImmutablePayload(parent)
        let delivery = Task { try await CloudDatabaseSaver.deliver(parent, reference: reference, environment: environment) }
        await upload.waitUntilStarted()
        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Second Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .saved = try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
            openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, environment: environment) else {
            await upload.open()
            return XCTFail("A save behind this process's own upload commits locally")
        }
        let childPayload = try Data(contentsOf: cacheURL)
        await upload.open()
        do { _ = try await delivery.value; XCTFail("Expected the rejection to surface") } catch {}

        let journal = try PendingUploadQueue.readJournal(for: reference.id)
        XCTAssertEqual(journal.map { CloudJournalDecision.state(of: $0.marker) }, [.ready, .ready], "A proven rejection may be sent again")
        XCTAssertFalse(journal.contains(where: \.marker.isConflicted))
        let child = try XCTUnwrap(journal.last)
        let afterRejection = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .retained? = try await CloudDatabaseSaver.deliver(child, reference: afterRejection, environment: environment) else {
            return XCTFail("The child keeps waiting for its parent")
        }
        guard case .saved? = try await CloudDatabaseSaver.deliver(try XCTUnwrap(journal.first), reference: afterRejection, environment: environment) else {
            return XCTFail("The rejected parent is sent again")
        }
        let handed = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(handed.id, child.id)
        XCTAssertEqual(handed.marker.expectedRev, "rev-B")
        let settled = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .saved? = try await CloudDatabaseSaver.deliver(handed, reference: settled, environment: environment) else {
            return XCTFail("The child follows its parent")
        }
        let calls = await recorder.callCount()
        let last = await recorder.lastCall()
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(last?.data, childPayload)
        XCTAssertEqual(last?.expectedRev, "rev-B")
        XCTAssertNotEqual(parentPayload, childPayload)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
    }

    func testParentPreflightConflictWhileAChildIsChainedSendsNeitherAndDiscardTakesBoth() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let upload = SaveGate()
        let recorder = UploadRecorder()
        let remote = RemoteRevision("rev-A")
        let environment = makeEnvironment(
            getMetadata: { _ in remote.metadata },
            upload: { _, data, expectedRev, _ in
                await recorder.record(data: data, expectedRev: expectedRev)
                await upload.signalStarted()
                await upload.waitUntilOpen()
                throw CloudUploadRecovery.preflightConflict(remoteRevision: "rev-Z")
            }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        let parent = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let parentPayload = try PendingUploadQueue.readImmutablePayload(parent)
        let delivery = Task { try await CloudDatabaseSaver.deliver(parent, reference: reference, environment: environment) }
        await upload.waitUntilStarted()
        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Second Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .saved = try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
            openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, environment: environment) else {
            await upload.open()
            return XCTFail("A save behind this process's own upload commits locally")
        }
        let childPayload = try Data(contentsOf: cacheURL)
        await upload.open()
        guard case .conflict? = try await delivery.value else { return XCTFail("A preflight conflict is a conflict") }

        let journal = try PendingUploadQueue.readJournal(for: reference.id)
        XCTAssertEqual(journal.count, 2)
        XCTAssertTrue(try XCTUnwrap(journal.first).marker.isConflicted)
        let afterConflict = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        for stored in journal {
            guard let result = try await CloudDatabaseSaver.deliver(stored, reference: afterConflict, environment: environment) else {
                return XCTFail("Expected a delivery verdict")
            }
            if case .saved = result { return XCTFail("Neither the conflicted parent nor its child may be sent") }
        }
        let calls = await recorder.callCount()
        XCTAssertEqual(calls, 1)

        let discarded2 = await CloudSyncCoordinator.discardConflictedPendingUploads(for: afterConflict)
        XCTAssertEqual(discarded2, 2,
                       "The child carries the parent's change, so discarding the parent takes it too")
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(try retainedBackups(for: reference), [parentPayload, childPayload])
    }

    func testParentRetiringBetweenTheChildsAdmissionAndPreparationLeavesTheChildOnTheConfirmedRevision() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let upload = SaveGate()
        let recorder = UploadRecorder()
        let remote = RemoteRevision("rev-A")
        let environment = makeEnvironment(
            getMetadata: { _ in remote.metadata },
            upload: { _, data, expectedRev, _ in
                await recorder.record(data: data, expectedRev: expectedRev)
                guard await recorder.callCount() == 1 else { return remote.store(data, as: "rev-C") }
                await upload.signalStarted()
                await upload.waitUntilOpen()
                return remote.store(data, as: "rev-B")
            },
            downloadRemoteData: { _ in throw TestError.unexpectedRemoteDownload }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        let parent = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let parentPayload = try PendingUploadQueue.readImmutablePayload(parent)
        let delivery = Task { try await CloudDatabaseSaver.deliver(parent, reference: reference, environment: environment) }
        await upload.waitUntilStarted()

        // Encryption runs after admission listed the live parent and before preparation reads the journal again.
        let admitted = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        var held = environment
        let encrypt = held.encryptDraft
        held.encryptDraft = { draft, key, header, policy in
            let written = try encrypt(draft, key, header, policy)
            admitted.signal()
            _ = resume.wait(timeout: .now() + 60)
            return written
        }
        let saving = held
        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Second Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        let save = Task {
            try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
                openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, environment: saving)
        }
        let waitForAdmission: @Sendable () -> Bool = { admitted.wait(timeout: .now() + 60) == .success }
        let wasAdmitted = await Task.detached { waitForAdmission() }.value
        XCTAssertTrue(wasAdmitted)
        await upload.open()
        guard case .saved? = try await delivery.value else { resume.signal(); return XCTFail("Expected the parent to be delivered") }
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty, "The parent retired before the child prepared")
        resume.signal()
        guard case .saved = try await save.value else { return XCTFail("The child commits on the parent's confirmed revision") }

        let child = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertNil(child.marker.predecessorOperationID)
        XCTAssertEqual(child.marker.remoteBaseSHA512, FileDigest.sha512(parentPayload))
        XCTAssertEqual(child.marker.expectedRev, "rev-B", "Recorded with the registry it was prepared against, not the caller's snapshot")
        let childPayload = try Data(contentsOf: cacheURL)
        let settled = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        guard case .saved? = try await CloudDatabaseSaver.deliver(child, reference: settled, environment: environment) else {
            return XCTFail("The child is delivered against the parent's revision")
        }
        let calls = await recorder.callCount()
        let last = await recorder.lastCall()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(last?.data, childPayload)
        XCTAssertEqual(last?.expectedRev, "rev-B")
        XCTAssertTrue(try Self.entryTitles(in: childPayload, password: fixturePassword).isSuperset(of: ["First Edit", "Second Edit"]))
    }

    func testReencryptionDuringThisProcessesUploadDoesNotChainBehindIt() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let upload = SaveGate()
        let remote = RemoteRevision("rev-A")
        let environment = makeEnvironment(
            getMetadata: { _ in remote.metadata },
            upload: { _, data, _, _ in
                await upload.signalStarted()
                await upload.waitUntilOpen()
                return remote.store(data, as: "rev-B")
            }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        let firstPayload = try Data(contentsOf: cacheURL)
        let parent = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let delivery = Task { try await CloudDatabaseSaver.deliver(parent, reference: reference, environment: environment) }
        await upload.waitUntilStarted()

        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Re-encrypted Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        do {
            _ = try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
                openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, kdfPolicy: .mainApp,
                encryptionSettings: EncryptionSettingsChange(cipherID: KDBXOuterCipher.chaCha20.uuid), environment: environment)
            XCTFail("Re-encryption never chains behind an upload")
        } catch {
            XCTAssertTrue(error is CloudSaveRecoveryWarning, "Got \(error)")
        }
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).map(\.id), [parent.id])
        XCTAssertEqual(try Data(contentsOf: cacheURL), firstPayload)
        await upload.open()
        guard case .saved? = try await delivery.value else { return XCTFail("Expected the held upload to be delivered") }
    }

    func testSaveThatDoesNotDescendFromTheLiveUploadIsRefusedWithoutWriting() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cacheURL)
        let first = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "First Edit")
        let environment = makeEnvironment(
            getMetadata: { _ in throw CloudProviderError.networkUnavailable },
            upload: { _, _, _, _ in throw CloudProviderError.networkUnavailable }
        )
        guard case .saved = try await CloudDatabaseSaver.save(draft: first.draft, reference: reference,
            compositeKey: first.compositeKey, openTimeSHA512: first.openTimeSHA512, expectedRev: "rev-A",
            environment: environment) else { return XCTFail("Expected the first save to commit locally") }
        let attempt = UUID()
        CloudDatabaseSaver.LiveUploads.shared.begin(attempt, database: reference.id)
        defer { CloudDatabaseSaver.LiveUploads.shared.end(attempt) }
        var sending = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        sending.marker.uploadAttemptID = attempt
        sending.marker.attemptIsFenced = false
        sending = try PendingUploadQueue.update(sending)
        // A cache that no journal entry wrote leaves the new commit with no parent.
        try original.write(to: cacheURL)

        let second = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Second Edit")
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        do {
            _ = try await CloudDatabaseSaver.save(draft: second.draft, reference: current, compositeKey: second.compositeKey,
                openTimeSHA512: second.openTimeSHA512, expectedRev: current.expectedCloudRevision, environment: environment)
            XCTFail("A commit must descend from the live attempt it chains onto")
        } catch {
            XCTAssertEqual(error as? SaveError, .saveContextUnavailable, "A live attempt is not a recovery case: \(error)")
        }
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).map(\.id), [sending.id])
        XCTAssertEqual(try Data(contentsOf: cacheURL), original)
    }

    func testSaveHappyPathUploadsBytesUpdatesCacheAndMetadata() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Cloud Save Entry")
        let recorder = UploadRecorder()
        let uploadedMetadata = CloudFileMetadata(
            modifiedDate: Date(timeIntervalSince1970: 200),
            contentHash: "remote-hash-B",
            size: 512,
            rev: "rev-B"
        )
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return uploadedMetadata
            }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )
        guard case .saved? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Expected delivery of the locally committed ciphertext")
        }

        guard case .saved(let newSHA512, _, _) = result else {
            XCTFail("Expected save to succeed.")
            return
        }

        let firstUploadCall = await recorder.firstCall()
        let uploadCall = try XCTUnwrap(firstUploadCall)
        let uploadCallCount = await recorder.callCount()
        let cachedData = try Data(contentsOf: cacheURL)
        let updatedReference = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        let backupURL = try XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first)

        XCTAssertEqual(uploadCallCount, 1)
        XCTAssertEqual(uploadCall.expectedRev, "rev-A")
        XCTAssertEqual(cachedData, uploadCall.data)
        XCTAssertEqual(newSHA512, FileDigest.sha512(uploadCall.data))
        XCTAssertEqual(updatedReference.cloudSyncMetadata?.remoteRev, "rev-B")
        XCTAssertEqual(updatedReference.cloudSyncMetadata?.remoteContentHash, "remote-hash-B")
        XCTAssertEqual(updatedReference.cloudSyncMetadata?.remoteModifiedAt, updatedReference.cloudSyncMetadata?.lastSyncedAt)
        XCTAssertNotNil(updatedReference.cloudSyncMetadata?.remoteModifiedAt)
        XCTAssertNotNil(updatedReference.cloudSyncMetadata?.lastSyncedAt)
        XCTAssertNil(updatedReference.cloudSyncMetadata?.lastSyncIssue)
        XCTAssertEqual(try Data(contentsOf: backupURL), context.currentData)
    }

    func testSaveOfTheSessionVersionTakesItsHeaderWithoutParsingTheCache() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        defer { LocalDatabaseSaver.SessionHeaderStore.forget(databaseID: reference.id) }
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let currentData = try Data(contentsOf: cacheURL)
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: currentData, password: fixturePassword, sessionKey: sessionKey)
        let draft = try DatabaseDraft(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey,
            binaryPoolFields: parsed.header.innerHeaderBinaryFields).apply(.createEntry(
                parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup),
                draft: EntryDraftPayload(title: "Cloud Reused Header Entry")))
        LocalDatabaseSaver.SessionHeaderStore.record(.init(readFrom: parsed.header),
            fileSHA512: FileDigest.sha512(currentData), databaseID: reference.id)
        var environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 150), contentHash: "remote-hash-A",
                    size: Int64(currentData.count), rev: "rev-A")
            },
            upload: { _, data, _, progress in
                progress(1)
                return CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "remote-hash-B",
                    size: Int64(data.count), rev: "rev-B")
            }
        )
        environment.extractHeader = { _, _, _ in
            XCTFail("The session's version must not be parsed for its header.")
            throw CocoaError(.fileReadCorruptFile)
        }

        let result = try await CloudDatabaseSaver.save(draft: draft, reference: reference,
            compositeKey: KDBXCrypto.compositeKey(password: fixturePassword),
            openTimeSHA512: FileDigest.sha512(currentData), expectedRev: "rev-A", environment: environment)

        guard case .saved(let newSHA512, _, _) = result else { return XCTFail("Expected the save to succeed: \(result)") }
        let cached = try Data(contentsOf: cacheURL)
        XCTAssertEqual(FileDigest.sha512(cached), newSHA512)
        XCTAssertEqual(LocalDatabaseSaver.SessionHeaderStore.fields(databaseID: reference.id, fileSHA512: newSHA512),
            .init(writtenOver: parsed.header))
        let reparsed = try KDBXParser.parseWithMetaAndHeader(data: cached, password: fixturePassword,
            sessionKey: SymmetricKey(size: .bits256))
        XCTAssertTrue(reparsed.rootGroup.allEntries.contains { $0.title == "Cloud Reused Header Entry" })
        XCTAssertEqual(reparsed.header.innerHeaderBinaryFields, parsed.header.innerHeaderBinaryFields)
    }

    func testSaveTwofishDatabaseUploadsReparsableCipherPreservingBytes() async throws {
        let loaded = try KDBXCompatibilitySupport.load(
            .syntheticTwofish,
            bundle: Bundle(for: Self.self)
        )
        let reference = try makeCloudReference(remoteRev: "rev-A")
        try DatabaseListStore.cacheDatabaseCopy(loaded.sourceData, for: reference)
        let cleanDraft = DatabaseDraft(
            rootGroup: loaded.rootGroup,
            meta: loaded.meta,
            sessionKey: loaded.sessionKey
        )
        let parentGroupID = TestDatabaseSupport.visibleRootGroupID(in: loaded.rootGroup)
        let dirtyDraft = try cleanDraft.apply(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Twofish Cloud Entry", password: "twofish-secret")
            )
        )
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(loaded.sourceData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-B",
                    size: Int64(data.count),
                    rev: "rev-B"
                )
            }
        )

        _ = try await CloudDatabaseSaver.save(
            draft: dirtyDraft,
            reference: reference,
            compositeKey: loaded.compositeKey,
            openTimeSHA512: FileDigest.sha512(loaded.sourceData),
            expectedRev: "rev-A",
            environment: environment
        )

        guard case .saved? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("The real queued Twofish save must deliver before inspecting uploaded bytes")
        }
        let uploadCall = await recorder.firstCall()
        let uploaded = try XCTUnwrap(uploadCall?.data)
        let reparsed = try KDBXParser.parseWithMetaAndHeader(
            data: uploaded,
            compositeKey: loaded.compositeKey,
            sessionKey: loaded.sessionKey
        )
        XCTAssertEqual(reparsed.header.cipherID, KDBXOuterCipher.twofish256CBC.uuid)
        XCTAssertTrue(reparsed.rootGroup.allEntries.contains { $0.title == "Twofish Cloud Entry" })
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), uploaded)
    }

    func testDeliveryConflictRetainsCommittedCacheWithoutInternalRetry() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Remote Conflict Entry")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                throw CloudProviderError.conflict(remoteRev: "rev-B")
            },
            downloadRemoteData: { _ in context.currentData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local save must commit") }
        let intended = try Data(contentsOf: cacheURL)
        do {
            _ = try await deliverQueuedSave(reference: reference, environment: environment)
            XCTFail("The dispatched conflict must remain uncertain")
        } catch { XCTAssertEqual(error as? CloudProviderError, .conflict(remoteRev: "rev-B")) }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(CloudJournalDecision.state(of: retained.marker), .unresolved)
        for _ in 0..<2 {
            guard case .conflict? = try await CloudDatabaseSaver.deliver(retained, reference: reference, environment: environment) else {
                return XCTFail("Recovery must not dispatch the same attempt twice")
            }
        }
        let count = await recorder.callCount()
        XCTAssertEqual(count, 1)
        let recordedCall = await recorder.firstCall()
        let call = try XCTUnwrap(recordedCall)
        XCTAssertEqual(call.expectedRev, "rev-A")
        XCTAssertEqual(call.data, intended)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first)), context.currentData)

    }

    func testSaveRemoteRevChangedBeforeUploadReturnsConflictWithoutUploadAttempt() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Metadata Conflict Entry")
        let recorder = UploadRecorder()
        let remoteData = Data("remote-newer-rev".utf8)
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 175),
                    contentHash: "remote-hash-B",
                    size: 256,
                    rev: "rev-B"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-C",
                    size: Int64(data.count),
                    rev: "rev-C"
                )
            },
            downloadRemoteData: { _ in remoteData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local ciphertext must commit before delivery") }
        let intended = try Data(contentsOf: cacheURL)
        guard case .conflict? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Changed remote bytes must prevent delivery")
        }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertNotEqual(intended, context.currentData)

        let uploadCallCount = await recorder.callCount()

        XCTAssertEqual(uploadCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first)), context.currentData)
    }

    // MARK: - Stale-tag phantom-conflict guard

    // Revision tags can go stale without any real remote edit (OneDrive
    // rewrites cTag/eTag after async post-processing). A remote whose bytes
    // are identical to the opened copy has no conflict to resolve, so the
    // saver rebases onto the fresh rev instead of surfacing a phantom alert.

    func testSaveStaleRevWithByteIdenticalRemoteProceedsWithFreshRev() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Stale Tag Entry")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 160),
                    contentHash: "remote-hash-B",
                    size: Int64(context.currentData.count),
                    rev: "rev-B"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-C",
                    size: Int64(data.count),
                    rev: "rev-C"
                )
            },
            downloadRemoteData: { _ in
                return context.currentData
            }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )
        let delivery = try await deliverQueuedSave(reference: reference, environment: environment)
        guard case .saved? = delivery else {
            return XCTFail("Expected delivery of the locally committed ciphertext")
        }

        guard case .saved = result else {
            XCTFail("A stale rev over byte-identical remote content must not conflict.")
            return
        }

        let firstUploadCall = await recorder.firstCall()
        let uploadCall = try XCTUnwrap(firstUploadCall)
        let uploadCallCount = await recorder.callCount()
        let updatedReference = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))

        XCTAssertEqual(uploadCallCount, 1)
        XCTAssertEqual(uploadCall.expectedRev, "rev-B", "The save must rebase onto the fresh rev.")
        XCTAssertEqual(updatedReference.cloudSyncMetadata?.remoteRev, "rev-C")
    }

    // The merge flow's shape on cloud: the cache still holds the bytes the
    // session opened (nothing local moved), the remote has genuinely advanced,
    // and the draft already contains that remote's content. Passing its hash
    // as the reconciled state is what lets the save rebase onto the fresh rev
    // instead of bouncing off the same conflict forever.

    func testSaveWithReconciledRemoteHashRebasesOntoTheDivergedRemote() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Merged Cloud Entry")
        let reconciledRemoteData = Data("reconciled-remote-bytes".utf8)
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 160),
                    contentHash: "remote-hash-B",
                    size: Int64(reconciledRemoteData.count),
                    rev: "rev-B"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-C",
                    size: Int64(data.count),
                    rev: "rev-C"
                )
            },
            downloadRemoteData: { _ in reconciledRemoteData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            reconciledRemoteSHA512: FileDigest.sha512(reconciledRemoteData),
            expectedRev: "rev-A",
            kdfPolicy: .mainApp,
            environment: environment
        )
        guard case .saved? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Expected delivery of the locally committed ciphertext")
        }

        guard case .saved = result else {
            XCTFail("A merge save must replace the remote it reconciled.")
            return
        }

        let firstUploadCall = await recorder.firstCall()
        let uploadCallCount = await recorder.callCount()
        let uploadCall = try XCTUnwrap(firstUploadCall)
        XCTAssertEqual(uploadCall.expectedRev, "rev-B", "The merge save must rebase onto the diverged head.")
        XCTAssertEqual(uploadCallCount, 1)
    }

    /// A manual-policy open never looks at the remote copy, so the save is
    /// the first point that does. It must still stop when the remote moved
    /// on since the last sync rather than overwrite it.
    func testSaveAfterManualPolicyOpenConflictsWhenRemoteChangedSinceLastSync() async throws {
        var reference = try makeCloudReference(remoteRev: "rev-A")
        reference.cloudSyncPolicy = .manual
        DatabaseListStore.testUpsert(reference)
        let opened = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in
                XCTFail("A manual-policy open must not resolve a provider")
                return nil
            }
        )
        XCTAssertEqual(opened.status, .refreshSkipped)

        let cacheURL = DatabaseListStore.cacheLocation(for: opened.reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Manual Policy Entry")
        let recorder = UploadRecorder()
        let remoteData = Data("edited-on-another-device".utf8)
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 175),
                    contentHash: "remote-hash-B",
                    size: 256,
                    rev: "rev-B"
                )
            },
            upload: { _, data, expectedRev, _ in
                await recorder.record(data: data, expectedRev: expectedRev)
                return CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: Int64(data.count), rev: "rev-C")
            },
            downloadRemoteData: { _ in remoteData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: opened.reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: FileDigest.sha512(opened.data),
            expectedRev: opened.reference.expectedCloudRevision,
            kdfPolicy: .mainApp,
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local ciphertext must commit before delivery") }
        let intended = try Data(contentsOf: cacheURL)
        guard case .conflict? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Changed remote bytes must prevent delivery")
        }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertNotEqual(intended, context.currentData)
        let uploadCallCount = await recorder.callCount()
        XCTAssertEqual(uploadCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
    }

    func testSaveWithoutReconciledRemoteHashStillConflictsOnTheSameDivergence() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Unmerged Cloud Entry")
        let divergedRemoteData = Data("diverged-remote-bytes".utf8)
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 160),
                    contentHash: "remote-hash-B",
                    size: Int64(divergedRemoteData.count),
                    rev: "rev-B"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-C",
                    size: Int64(data.count),
                    rev: "rev-C"
                )
            },
            downloadRemoteData: { _ in divergedRemoteData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            kdfPolicy: .mainApp,
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local ciphertext must commit before delivery") }
        let intended = try Data(contentsOf: cacheURL)
        guard case .conflict? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Changed remote bytes must prevent delivery")
        }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertNotEqual(intended, context.currentData)
        let uploadCallCount = await recorder.callCount()
        XCTAssertEqual(uploadCallCount, 0)
    }

    /// Reproduces the original OneDrive failure directly: upload responses
    /// stripped of rev and hash while `getMetadata` reports the server's own
    /// tag. The second save in a session must still succeed.
    func testSecondSaveSucceedsWhenUploadResponsesAreStrippedOfRevAndHash() async throws {
        var reference = try makeCloudReference(remoteRev: "rev-A")
        let initialData = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 160),
                    contentHash: "quickXor:server-hash",
                    size: Int64(initialData.count),
                    rev: "rev-server"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: nil,
                    size: Int64(data.count),
                    rev: nil
                )
            },
            downloadRemoteData: { _ in
                // The remote holds whatever was uploaded last.
                await recorder.lastCall()?.data ?? initialData
            }
        )

        for index in 0..<2 {
            let cacheURL = DatabaseListStore.cacheLocation(for: reference)
            let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Stripped Metadata Entry \(index)")

            let result = try await CloudDatabaseSaver.save(
                draft: context.draft,
                reference: reference,
                compositeKey: context.compositeKey,
                openTimeSHA512: context.openTimeSHA512,
                expectedRev: reference.expectedCloudRevision,
                environment: environment
            )
            guard case .saved? = try await deliverQueuedSave(reference: reference, environment: environment) else {
                return XCTFail("Expected delivery of the locally committed ciphertext")
            }

            guard case .saved = result else {
                XCTFail("Save \(index) must succeed despite stripped upload metadata.")
                return
            }

            reference = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        }

        let uploadCallCount = await recorder.callCount()
        let recordedLastCall = await recorder.lastCall()
        let lastUploadCall = try XCTUnwrap(recordedLastCall)
        XCTAssertEqual(uploadCallCount, 2)
        XCTAssertEqual(lastUploadCall.expectedRev, "rev-server")
    }

    func testDeliveryConflictWithIdenticalRemoteStillDoesNotResend() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Stale 412 Entry")
        let recorder = UploadRecorder()
        // Pre-check sees the recorded rev; the post-412 refresh sees the
        // mutated one.
        let revisions = RevisionSequence(["rev-A", "rev-B"])
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: await revisions.next()
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                if await recorder.callCount() == 1 {
                    throw CloudProviderError.conflict(remoteRev: "rev-B")
                }
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-C",
                    size: Int64(data.count),
                    rev: "rev-C"
                )
            },
            downloadRemoteData: { _ in context.currentData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local save must commit") }
        let intended = try Data(contentsOf: cacheURL)
        do {
            _ = try await deliverQueuedSave(reference: reference, environment: environment)
            XCTFail("The dispatched conflict must remain uncertain")
        } catch { XCTAssertEqual(error as? CloudProviderError, .conflict(remoteRev: "rev-B")) }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(CloudJournalDecision.state(of: retained.marker), .unresolved)
        for _ in 0..<2 {
            guard case .conflict? = try await CloudDatabaseSaver.deliver(retained, reference: reference, environment: environment) else {
                return XCTFail("Recovery must not dispatch the same attempt twice")
            }
        }
        let count = await recorder.callCount()
        XCTAssertEqual(count, 1)
        let recordedCall = await recorder.firstCall()
        let call = try XCTUnwrap(recordedCall)
        XCTAssertEqual(call.expectedRev, "rev-A")
        XCTAssertEqual(call.data, intended)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first)), context.currentData)

    }

    func testRepeatedRecoveryAfterDispatchConflictNeverRetries() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Persistent 412 Entry")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                throw CloudProviderError.conflict(remoteRev: "rev-B")
            },
            downloadRemoteData: { _ in context.currentData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local save must commit") }
        let intended = try Data(contentsOf: cacheURL)
        do {
            _ = try await deliverQueuedSave(reference: reference, environment: environment)
            XCTFail("The dispatched conflict must remain uncertain")
        } catch { XCTAssertEqual(error as? CloudProviderError, .conflict(remoteRev: "rev-B")) }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(CloudJournalDecision.state(of: retained.marker), .unresolved)
        for _ in 0..<2 {
            guard case .conflict? = try await CloudDatabaseSaver.deliver(retained, reference: reference, environment: environment) else {
                return XCTFail("Recovery must not dispatch the same attempt twice")
            }
        }
        let count = await recorder.callCount()
        XCTAssertEqual(count, 1)
        let recordedCall = await recorder.firstCall()
        let call = try XCTUnwrap(recordedCall)
        XCTAssertEqual(call.expectedRev, "rev-A")
        XCTAssertEqual(call.data, intended)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first)), context.currentData)

    }

    func testSaveLocalCacheChangedSinceOpenReturnsConflictBeforeUploadAttempted() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Local Conflict Entry")
        let recorder = UploadRecorder()
        let locallyChangedData = Data("cache-changed-after-open".utf8)
        try locallyChangedData.write(to: cacheURL, options: .atomic)
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: 256,
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-B",
                    size: Int64(data.count),
                    rev: "rev-B"
                )
            }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )

        guard case .conflict(let remoteSHA512, let conflictData) = result else {
            XCTFail("Expected save conflict.")
            return
        }

        let uploadCallCount = await recorder.callCount()

        XCTAssertEqual(uploadCallCount, 0)
        XCTAssertEqual(remoteSHA512, FileDigest.sha512(locallyChangedData))
        XCTAssertEqual(conflictData, locallyChangedData)
        XCTAssertEqual(try Data(contentsOf: cacheURL), locallyChangedData)
        XCTAssertTrue(DatabaseListStore.recentBackups(for: reference).isEmpty)
    }

    func testSaveWriteScopeMissingThrowsWriteScopeRequired() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Write Scope Entry")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                throw CloudProviderError.writeScopeRequired
            }
        )

        let local = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )
        guard case .saved = local else { return XCTFail("Local save must commit") }
        let intended = try Data(contentsOf: cacheURL)
        do {
            _ = try await deliverQueuedSave(reference: reference, environment: environment)
            XCTFail("Expected save to throw a write-scope error.")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .writeScopeRequired)
        }

        let uploadCallCount = await recorder.callCount()

        XCTAssertEqual(uploadCallCount, 1)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        guard case .conflict? = try await CloudDatabaseSaver.deliver(retained, reference: reference, environment: environment) else { return XCTFail("Uncertain dispatch must not resend") }
        let countAfterRecovery = await recorder.callCount()
        XCTAssertEqual(countAfterRecovery, 1)
        // The pre-save backup is written before the upload, so a failed upload
        // still leaves a backup of the pre-save local bytes behind.
        let backupURL = try XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first)
        XCTAssertEqual(try Data(contentsOf: backupURL), context.currentData)
    }

    func testSaveNetworkFailureDoesNotCorruptCache() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Offline Save Entry")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(0.5)
                throw CloudProviderError.networkUnavailable
            }
        )

        let local = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            environment: environment
        )
        guard case .saved = local else { return XCTFail("Local save must commit") }
        let intended = try Data(contentsOf: cacheURL)
        do {
            _ = try await deliverQueuedSave(reference: reference, environment: environment)
            XCTFail("Expected save to throw on network failure.")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .networkUnavailable)
        }

        let uploadCallCount = await recorder.callCount()

        XCTAssertEqual(uploadCallCount, 1)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        guard case .conflict? = try await CloudDatabaseSaver.deliver(retained, reference: reference, environment: environment) else { return XCTFail("Uncertain dispatch must not resend") }
        let countAfterRecovery = await recorder.callCount()
        XCTAssertEqual(countAfterRecovery, 1)
        // The pre-save backup is written before the upload, so a failed upload
        // still leaves a backup of the pre-save local bytes behind.
        let backupURL = try XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first)
        XCTAssertEqual(try Data(contentsOf: backupURL), context.currentData)
    }

    func testSaveSavesBackupLikeLocalSaverAndPrunesToFiveNewest() async throws {
        var reference = try makeCloudReference(remoteRev: "rev-0")
        let dates = TestDateSequence(
            dates: (0..<7).map { Date(timeIntervalSince1970: 1_000 + Double($0)) }
        )

        var priorVersions: [Data] = []
        for index in 0..<7 {
            let currentReference = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
            let cacheURL = DatabaseListStore.cacheLocation(for: currentReference)
            let context = try makeDirtySaveContext(
                cacheURL: cacheURL,
                entryTitle: "Prune Cloud Entry \(index)"
            )
            priorVersions.append(context.currentData)
            let nextRev = "rev-\(index + 1)"
            let environment = makeEnvironment(
                getMetadata: { reference in
                    CloudFileMetadata(
                        modifiedDate: Date(timeIntervalSince1970: 100 + Double(index)),
                        contentHash: "remote-hash-\(index)",
                        size: Int64(context.currentData.count),
                        rev: reference.expectedCloudRevision
                    )
                },
                upload: { _, data, expectedRev, progress in
                    progress(1)
                    return CloudFileMetadata(
                        modifiedDate: Date(timeIntervalSince1970: 200 + Double(index)),
                        contentHash: "remote-hash-\(index + 1)",
                        size: Int64(data.count),
                        rev: nextRev
                    )
                },
                now: {
                    dates.next()
                }
            )

            let result = try await CloudDatabaseSaver.save(
                draft: context.draft,
                reference: currentReference,
                compositeKey: context.compositeKey,
                openTimeSHA512: context.openTimeSHA512,
                expectedRev: currentReference.expectedCloudRevision,
                environment: environment
            )
            guard case .saved? = try await deliverQueuedSave(reference: currentReference, environment: environment) else {
                return XCTFail("Expected delivery of the locally committed ciphertext")
            }

            guard case .saved = result else {
                XCTFail("Expected save \(index) to succeed.")
                return
            }

            reference = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        }

        let backups = DatabaseListStore.recentBackups(for: reference)
        let backupContents = try backups.map { try Data(contentsOf: $0) }

        XCTAssertEqual(backups.count, 5)
        XCTAssertEqual(backupContents, Array(priorVersions.suffix(5).reversed()))
    }

    func testSaveLegacyKDBX31ThrowsDatabaseIsReadOnlyBeforeUpload() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A", fixtureName: "legacy-kdbx31")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Legacy Cloud Save")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { reference in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: reference.expectedCloudRevision
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-B",
                    size: Int64(data.count),
                    rev: "rev-B"
                )
            }
        )

        do {
            _ = try await CloudDatabaseSaver.save(
                draft: context.draft,
                reference: reference,
                compositeKey: context.compositeKey,
                openTimeSHA512: context.openTimeSHA512,
                expectedRev: "rev-A",
                environment: environment
            )
            XCTFail("Expected legacy KDBX3 cloud save to stay read-only.")
        } catch let error as SaveError {
            XCTAssertEqual(error, .databaseIsReadOnly)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let uploadCallCount = await recorder.callCount()
        XCTAssertEqual(uploadCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: cacheURL), context.currentData)
    }

    // MARK: - Rekey (change master key, #59)

    func testConfirmedRekeyRejectsForeignAuthorityBeforeCacheOrKeyEffects() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: "new-key")
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        var foreign = reference
        foreign.keyFileFilename = "foreign-key"
        DatabaseListStore.testUpsert(foreign)
        var deleted = false
        let result = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output,
            backup: { _, _ in XCTFail("No backup on rejected authority") }, deleteOldKeys: { _ in deleted = true })
        guard case .rejected = result else { return XCTFail("Expected rejection") }
        for change in 0..<2 {
            var newer = reference
            newer.updateCloudSyncMetadata {
                if change == 0 { $0.localHeadOperationID = UUID() } else { $0.keyEpoch = UUID() }
            }
            DatabaseListStore.testUpsert(newer)
            let rejected = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output,
                backup: { _, _ in XCTFail("No backup on rejected authority") }, deleteOldKeys: { _ in deleted = true })
            guard case .rejected = rejected else { return XCTFail("Expected head or epoch rejection") }
        }
        XCTAssertFalse(deleted)
        XCTAssertEqual(try Data(contentsOf: cache), original)
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).first?.id, marker.id)
    }

    func testConfirmedRekeyRejectsOtherRegistryRowSharingCachePath() throws {
        var reference = try makeCloudReference(remoteRev: "rev-A")
        let metadata = try XCTUnwrap(reference.cloudSyncMetadata)
        reference.source = .cloud(CloudSyncMetadata(provider: metadata.provider, accountId: "a/b", fileId: metadata.fileId,
            displayPath: metadata.displayPath, remoteContentHash: metadata.remoteContentHash, remoteModifiedAt: metadata.remoteModifiedAt,
            remoteRev: metadata.remoteRev, lastSyncedAt: nil, lastSyncIssue: nil))
        DatabaseListStore.testUpsert(reference)
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = Data("original encrypted payload".utf8)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        let foreign = DatabaseReference(id: UUID(), nickname: nil, filename: reference.filename, bookmarkData: nil,
            keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil, addedAt: .now,
            colorTag: nil, legacyKeychainFilename: nil,
            source: .cloud(CloudSyncMetadata(provider: metadata.provider, accountId: "a?b", fileId: metadata.fileId,
                displayPath: metadata.displayPath, remoteContentHash: nil, remoteModifiedAt: nil, lastSyncedAt: nil, lastSyncIssue: nil)))
        XCTAssertEqual(DatabaseListStore.cacheLocation(for: foreign).standardizedFileURL, cache.standardizedFileURL)
        DatabaseListStore.testUpsert(foreign)
        var deleted = false
        let result = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output,
            backup: { _, _ in XCTFail("Foreign cache") }, deleteOldKeys: { _ in deleted = true })
        guard case .rejected = result else { return XCTFail("Expected collision rejection") }
        XCTAssertFalse(deleted)
        XCTAssertEqual(try Data(contentsOf: cache), original)
    }

    func testConfirmedRekeyRegistryUnconfirmedRetriesSameMarkerWithoutReplacement() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        _ = try PendingLocalSaveStore.prepareSource(original, for: reference.id,
            masterKeyChangedAt: reference.lastMasterKeyChangeAt, baseCacheSHA512: FileDigest.sha512(original))
        let pending = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertEqual(try PendingLocalSaveStore.discard(pending), .resolved)
        let oldEpoch = try PendingLocalSaveStore.captureCacheReadLease(for: reference).epochID
        XCTAssertNotNil(oldEpoch)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: "new-key")
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker.marker.confirmedRemoteRev = "rev-B"
        marker.marker.confirmedRemoteHash = "hash-B"
        marker = try PendingUploadQueue.update(marker)
        var io = DurableFileWriteIO()
        io.afterPublication = { _ in throw CocoaError(.fileWriteUnknown) }
        var deleted = 0
        let first = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output, registryIO: io,
            backup: { _, _ in }, deleteOldKeys: { _ in deleted += 1 })
        guard case .registryUnconfirmed = first else { return XCTFail("Expected unconfirmed registry") }
        XCTAssertEqual(try Data(contentsOf: cache), output)
        XCTAssertEqual(deleted, 1)
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).first?.id, marker.id)
        let second = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output,
            backup: { _, _ in XCTFail("Already installed") }, deleteOldKeys: { _ in deleted += 1 })
        guard case .durable(let installed) = second else { return XCTFail("Expected durable confirmation") }
        XCTAssertEqual(installed.cloudSyncMetadata?.localHeadOperationID, marker.id)
        XCTAssertEqual(installed.cloudSyncMetadata?.keyEpoch, change.epoch)
        XCTAssertEqual(installed.cloudSyncMetadata?.remoteRev, "rev-B")
        XCTAssertEqual(installed.cloudSyncMetadata?.remoteContentHash, "hash-B")
        XCTAssertEqual(installed.cloudSyncMetadata?.lastSyncedAt, marker.marker.confirmedAt)
        XCTAssertEqual(try PendingLocalSaveStore.captureCacheReadLease(for: installed).epochID, marker.id)
        XCTAssertThrowsError(try PendingLocalSaveStore.captureCacheReadLease(for: reference))
        XCTAssertEqual(deleted, 1)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
    }

    func testConfirmedRekeyRegistryFailureKeepsOutputAndJournalForRetry() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        var io = DurableFileWriteIO()
        io.write = { _, _, _ in 0 }
        let first = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output, registryIO: io,
            backup: { _, _ in }, deleteOldKeys: { _ in })
        guard case .registryNotPublished = first else { return XCTFail("Expected registry write failure") }
        XCTAssertEqual(try Data(contentsOf: cache), output)
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).first?.id, marker.id)
        XCTAssertEqual(try DatabaseListStore.readDatabasesStrict().first { $0.id == reference.id }?.cloudSyncMetadata?.keyEpoch,
                       reference.cloudSyncMetadata?.keyEpoch)
        let retry = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output,
            backup: { _, _ in XCTFail("Output was already installed") }, deleteOldKeys: { _ in })
        guard case .durable = retry else { return XCTFail("Expected same-operation confirmation") }
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(try Data(contentsOf: cache), output)
    }

    func testConfirmedRekeyRetirementSyncFailureRetainsRecoveryMaterial() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        var queue = PendingUploadQueue.Environment.live
        queue.synchronizeRetirementDirectory = { _ in throw CocoaError(.fileWriteUnknown) }
        var deleted = 0
        let first = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output, queue: queue,
            backup: { _, _ in }, deleteOldKeys: { _ in deleted += 1 })
        guard case .retirementUnconfirmed = first else { return XCTFail("Expected uncertain retirement") }
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).first?.marker, marker.marker)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(marker), output)
        XCTAssertEqual(try Data(contentsOf: cache), output)
        let retry = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output,
            backup: { _, _ in XCTFail("Already installed") }, deleteOldKeys: { _ in deleted += 1 })
        guard case .durable = retry else { return XCTFail("Expected durable retirement") }
        XCTAssertEqual(deleted, 1)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
    }

    func testConfirmedRekeyDoesNotRetireChangedMarkerAfterRegistryPublication() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        let captured = marker
        var io = DurableFileWriteIO()
        io.afterPublication = { _ in
            var changed = captured
            changed.marker.isConflicted = true
            _ = try PendingUploadQueue.update(changed)
        }
        let result = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output, registryIO: io,
            backup: { _, _ in }, deleteOldKeys: { _ in })
        guard case .retirementUnconfirmed = result else { return XCTFail("Expected retained changed marker") }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertTrue(retained.marker.isConflicted)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), output)
        XCTAssertEqual(try Data(contentsOf: cache), output)
    }

    func testConfirmedRekeyStagingFailureDoesNotDeleteKeys() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        var io = LocalDatabaseSaver.ReplacementIO()
        io.stage = { _, _ in throw CocoaError(.fileWriteUnknown) }
        var deleted = false
        let result = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output, replacementIO: io,
            backup: { _, _ in }, deleteOldKeys: { _ in deleted = true })
        guard case .rejected = result else { return XCTFail("Expected staging rejection") }
        XCTAssertFalse(deleted)
        XCTAssertEqual(try Data(contentsOf: cache), original)
    }

    func testConfirmedRekeyCacheSyncFailureRetainsMarkerAndDoesNotPublishRegistry() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        var io = LocalDatabaseSaver.ReplacementIO()
        io.synchronize = { _ in throw CocoaError(.fileWriteUnknown) }
        let result = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output, replacementIO: io,
            backup: { _, _ in }, deleteOldKeys: { _ in })
        guard case .cacheUnconfirmed = result else { return XCTFail("Expected unconfirmed cache") }
        XCTAssertEqual(try Data(contentsOf: cache), output)
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).first?.id, marker.id)
        XCTAssertEqual(try DatabaseListStore.readDatabasesStrict().first { $0.id == reference.id }?.cloudSyncMetadata?.keyEpoch,
                       reference.cloudSyncMetadata?.keyEpoch)
    }

    func testConfirmedRekeyInstallsMissingCacheUnderCapturedAuthority() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let original = try Data(contentsOf: cache)
        let output = Data("new encrypted payload".utf8)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        var marker = try PendingUploadQueue.prepare(reference: reference, currentData: original, intendedData: output, cacheURL: cache, keyChange: change)
        marker.marker.confirmedAt = Date(timeIntervalSince1970: 1234)
        marker = try PendingUploadQueue.update(marker)
        try FileManager.default.removeItem(at: cache)
        let result = DatabaseListStore.publishConfirmedCloudRekey(marker, cache: cache, bytes: output,
            backup: { _, _ in XCTFail("Missing cache") }, deleteOldKeys: { _ in })
        guard case .durable = result else { return XCTFail("Expected installed cache") }
        XCTAssertEqual(try Data(contentsOf: cache), output)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
    }

    func testRekeyRegistryFailureRecoversSameConfirmedUploadWithoutResend() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A", remoteContentHash: "hash-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cache, entryTitle: "Rekey recovery")
        let key = try KDBXCrypto.compositeKey(password: "new-rekey-test", keyFileData: nil)
        let recorder = UploadRecorder()
        var environment = makeEnvironment(
            getMetadata: { _ in CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: Int64(context.currentData.count), rev: "rev-A") },
            upload: { _, data, rev, _ in
                await recorder.record(data: data, expectedRev: rev)
                return CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: Int64(data.count), rev: nil)
            }, downloadRemoteData: { _ in context.currentData })
        environment.rekeyRegistryIO.write = { _, _, _ in 0 }
        _ = try await CloudDatabaseSaver.$keyChange.withValue(.init(keyFileBookmarkData: nil, keyFileFilename: nil)) {
            try await CloudDatabaseSaver.save(draft: context.draft, reference: reference, compositeKey: context.compositeKey,
                openTimeSHA512: context.openTimeSHA512, expectedRev: "rev-A", kdfPolicy: .mainApp,
                newCompositeKey: key, environment: environment)
        }
        let stored = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertNotNil(stored.marker.confirmedAt)
        let before = await recorder.callCount()
        XCTAssertEqual(before, 1)
        environment.rekeyRegistryIO = .init()
        guard case .saved? = try CloudDatabaseSaver.recoverConfirmed(stored, reference: reference, environment: environment) else {
            return XCTFail("Expected confirmed local reconciliation")
        }
        let after = await recorder.callCount()
        XCTAssertEqual(after, 1)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        let persisted = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        XCTAssertNil(persisted.cloudSyncMetadata?.remoteRev)
        XCTAssertNil(persisted.cloudSyncMetadata?.remoteContentHash)
    }

    func testRekeySaveUploadsBytesEncryptedWithNewKey() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Cloud Rekey Entry")
        let newPassword = "rotated-master-123"
        let newCompositeKey = try KDBXCrypto.compositeKey(password: newPassword, keyFileData: nil)
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-B",
                    size: Int64(data.count),
                    rev: "rev-B"
                )
            },
            downloadRemoteData: { _ in context.currentData }
        )

        let result = try await CloudDatabaseSaver.$keyChange.withValue(.init(keyFileBookmarkData: nil, keyFileFilename: nil)) {
            try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            kdfPolicy: .mainApp,
            newCompositeKey: newCompositeKey,
            environment: environment
        )
        }

        guard case .saved = result else {
            XCTFail("Expected rekey save to succeed.")
            return
        }

        let uploadCall = await recorder.firstCall()
        let uploaded = try XCTUnwrap(uploadCall?.data)
        let reparsed = try KDBXParser.parseWithMeta(
            data: uploaded,
            password: newPassword,
            sessionKey: SymmetricKey(size: .bits256)
        )
        XCTAssertTrue(reparsed.rootGroup.allEntries.contains { $0.title == "Cloud Rekey Entry" })
        XCTAssertThrowsError(
            try KDBXParser.parseWithMeta(
                data: uploaded,
                password: fixturePassword,
                sessionKey: SymmetricKey(size: .bits256)
            ),
            "The old credentials must no longer open the uploaded bytes."
        )
        XCTAssertEqual(try Data(contentsOf: cacheURL), uploaded)
    }

    func testRekeySaveConflictAbortsWithoutUpload() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Cloud Rekey Conflict Entry")
        let recorder = UploadRecorder()
        let remoteData = Data("remote-moved-during-rekey".utf8)
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 175),
                    contentHash: "remote-hash-B",
                    size: 256,
                    rev: "rev-B"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-C",
                    size: Int64(data.count),
                    rev: "rev-C"
                )
            },
            downloadRemoteData: { _ in remoteData }
        )

        let result = try await CloudDatabaseSaver.$keyChange.withValue(.init(keyFileBookmarkData: nil, keyFileFilename: nil)) {
            try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            kdfPolicy: .mainApp,
            newCompositeKey: try KDBXCrypto.compositeKey(password: "rotated-master-123", keyFileData: nil),
            environment: environment
        )
        }

        guard case .conflict = result else {
            XCTFail("Expected the rekey save to conflict.")
            return
        }

        let uploadCallCount = await recorder.callCount()
        XCTAssertEqual(uploadCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: cacheURL), context.currentData)
        XCTAssertTrue(DatabaseListStore.recentBackups(for: reference).isEmpty)
    }

    // MARK: - Encryption settings (#98)

    func testEncryptionSettingsSaveUploadsRewrittenHeaderUnderTheSameKey() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Cloud Settings Entry")
        let original = try KDBXFileSummary.inspect(data: context.currentData)
        XCTAssertNotEqual(original.cipher, .chaCha20, "Fixture precondition")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: "rev-A"
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-B",
                    size: Int64(data.count),
                    rev: "rev-B"
                )
            }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A",
            kdfPolicy: .mainApp,
            encryptionSettings: EncryptionSettingsChange(
                cipherID: KDBXOuterCipher.chaCha20.uuid,
                compressionFlags: original.isCompressed ? 0 : 1
            ),
            environment: environment
        )
        guard case .saved? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Expected delivery of the locally committed ciphertext")
        }

        guard case .saved = result else {
            XCTFail("Expected the encryption settings save to succeed.")
            return
        }

        let uploadCall = await recorder.firstCall()
        let uploaded = try XCTUnwrap(uploadCall?.data)
        XCTAssertEqual(uploadCall?.expectedRev, "rev-A")
        let saved = try KDBXFileSummary.inspect(data: uploaded)
        XCTAssertEqual(saved.cipher, .chaCha20)
        XCTAssertEqual(saved.isCompressed, !original.isCompressed)
        XCTAssertEqual(saved.keyDerivation, original.keyDerivation)
        let reparsed = try KDBXParser.parseWithMeta(
            data: uploaded,
            password: fixturePassword,
            sessionKey: SymmetricKey(size: .bits256)
        )
        XCTAssertTrue(reparsed.rootGroup.allEntries.contains { $0.title == "Cloud Settings Entry" })
        XCTAssertEqual(try Data(contentsOf: cacheURL), uploaded)
    }

    // MARK: - Saves with no recorded revision (M4)

    func testSaveWithoutRecordedRevConflictsWhenRemoteContentHashMoved() async throws {
        let reference = try makeCloudReference(remoteRev: nil, remoteContentHash: "remote-hash-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Legacy Reference Entry")
        let recorder = UploadRecorder()
        let remoteData = Data("remote-moved-on".utf8)
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 175),
                    contentHash: "remote-hash-B",
                    size: 256,
                    rev: nil
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-C",
                    size: Int64(data.count),
                    rev: nil
                )
            },
            downloadRemoteData: { _ in remoteData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: nil,
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local ciphertext must commit before delivery") }
        let intended = try Data(contentsOf: cacheURL)
        guard case .conflict? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Changed remote bytes must prevent delivery")
        }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertNotEqual(intended, context.currentData)

        let uploadCallCount = await recorder.callCount()

        XCTAssertEqual(uploadCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
    }

    func testSaveWithoutRecordedRevUploadsWhenRemoteContentHashStillMatches() async throws {
        let reference = try makeCloudReference(remoteRev: nil, remoteContentHash: "remote-hash-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Legacy Match Entry")
        let recorder = UploadRecorder()
        let downloads = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: "remote-hash-A",
                    size: Int64(context.currentData.count),
                    rev: nil
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: "remote-hash-B",
                    size: Int64(data.count),
                    rev: nil
                )
            },
            downloadRemoteData: { _ in
                await downloads.record(data: context.currentData, expectedRev: nil)
                return context.currentData
            }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: nil,
            environment: environment
        )
        guard case .saved? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Expected delivery of the locally committed ciphertext")
        }

        guard case .saved = result else {
            XCTFail("Expected a nil-rev save against an unchanged remote to succeed.")
            return
        }

        let uploadCallCount = await recorder.callCount()
        XCTAssertEqual(uploadCallCount, 1)
        let downloadCount = await downloads.callCount()
        XCTAssertEqual(downloadCount, 1)
    }

    func testSaveWithoutRecordedRevConflictsWhenRemoteReportsUnseenRevision() async throws {
        let reference = try makeCloudReference(remoteRev: nil, remoteContentHash: nil)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Unseen Revision Entry")
        let recorder = UploadRecorder()
        let remoteData = Data("remote-with-etag".utf8)
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 175),
                    contentHash: nil,
                    size: 256,
                    rev: "\"etag-we-never-recorded\""
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: nil,
                    size: Int64(data.count),
                    rev: "\"etag-B\""
                )
            },
            downloadRemoteData: { _ in remoteData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: nil,
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local ciphertext must commit before delivery") }
        let intended = try Data(contentsOf: cacheURL)
        guard case .conflict? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Changed remote bytes must prevent delivery")
        }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertNotEqual(intended, context.currentData)

        let uploadCallCount = await recorder.callCount()
        XCTAssertEqual(uploadCallCount, 0)
    }

    func testSaveWithoutRecordedRevRejectsDifferentBytesDespiteMatchingHash() async throws {
        let reference = try makeCloudReference(remoteRev: nil, remoteContentHash: "remote-hash-A")
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Unseen Revision Entry")
        let recorder = UploadRecorder()
        let remoteData = Data("remote-with-etag".utf8)
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 175),
                    contentHash: "remote-hash-A",
                    size: Int64(remoteData.count),
                    rev: nil
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: nil,
                    size: Int64(data.count),
                    rev: "\"etag-B\""
                )
            },
            downloadRemoteData: { _ in remoteData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: nil,
            environment: environment
        )

        guard case .saved = result else { return XCTFail("Local ciphertext must commit before delivery") }
        let intended = try Data(contentsOf: cacheURL)
        guard case .conflict? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Changed remote bytes must prevent delivery")
        }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), intended)
        XCTAssertEqual(try Data(contentsOf: cacheURL), intended)
        XCTAssertTrue(retained.marker.isConflicted)
        XCTAssertNotEqual(intended, context.currentData)

        let uploadCallCount = await recorder.callCount()
        XCTAssertEqual(uploadCallCount, 0)
    }

    /// The documented residue: a WebDAV server exposing neither an ETag nor a
    /// content hash offers nothing to verify against, so saves must keep
    /// working there rather than conflicting on every attempt.
    func testSaveAgainstProviderWithoutRevOrContentHashStillUploads() async throws {
        let reference = try makeCloudReference(remoteRev: nil, remoteContentHash: nil)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cacheURL, entryTitle: "Bare WebDAV Entry")
        let recorder = UploadRecorder()
        let environment = makeEnvironment(
            getMetadata: { _ in
                CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 150),
                    contentHash: nil,
                    size: Int64(context.currentData.count),
                    rev: nil
                )
            },
            upload: { _, data, expectedRev, progress in
                await recorder.record(data: data, expectedRev: expectedRev)
                progress(1)
                return CloudFileMetadata(
                    modifiedDate: Date(timeIntervalSince1970: 200),
                    contentHash: nil,
                    size: Int64(data.count),
                    rev: nil
                )
            },
            downloadRemoteData: { _ in context.currentData }
        )

        let result = try await CloudDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            expectedRev: nil,
            environment: environment
        )
        guard case .saved? = try await deliverQueuedSave(reference: reference, environment: environment) else {
            return XCTFail("Expected delivery of the locally committed ciphertext")
        }

        guard case .saved = result else {
            XCTFail("A provider without revisions or content hashes must still be savable.")
            return
        }

        let uploadCallCount = await recorder.callCount()
        let uploadedBytes = await recorder.firstCall()?.data
        XCTAssertEqual(uploadCallCount, 1)
        XCTAssertEqual(try Data(contentsOf: cacheURL), uploadedBytes)
    }

    func testJournalDeliveryWithoutExpectedRevConflictsWhenRemoteContentHashMoved() async throws {
        let reference = try makeCloudReference(remoteRev: nil, remoteContentHash: "remote-hash-A")
        let base = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        let context = try CloudJournalTestContext(reference: reference, base: base, payload: Data("autofill-ciphertext".utf8))
        let transport = CloudJournalTransport(remote: Data("moved-remote-ciphertext".utf8), revision: nil, contentHash: "remote-hash-B")
        let result = try await CloudDatabaseSaver.deliver(context.stored, reference: reference,
            environment: context.environment(transport: transport))
        guard case .conflict? = result else { return XCTFail("A nil revision must not blind-overwrite a moved remote") }
        XCTAssertEqual(transport.effects.uploads.count, 0)
        XCTAssertEqual(transport.effects.downloads, 1)
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(context.stored), context.payload)
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).map(\.id), [context.stored.id])
    }

    func testLostUploadAcknowledgementRetainsExactCiphertextAndNeverResends() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cache, entryTitle: "Retained journal entry")
        let uploads = UploadRecorder()
        var environment = makeEnvironment(getMetadata: { _ in
            CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: 0, rev: "rev-A")
        }, upload: { _, data, rev, _ in
            await uploads.record(data: data, expectedRev: rev)
            throw CloudProviderError.networkUnavailable
        })
        environment.downloadRemoteData = { _ in throw TestError.unexpectedRemoteDownload }
        let result = try await CloudDatabaseSaver.save(draft: context.draft, reference: reference,
            compositeKey: context.compositeKey, openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A", kdfPolicy: .mainApp, environment: environment)
        guard case .saved(let sha, _, _) = result else { return XCTFail("The durable shared copy completes the local save") }
        let prepared = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        let ciphertext = try Data(contentsOf: cache)
        XCTAssertEqual(FileDigest.sha512(ciphertext), sha)
        XCTAssertEqual(CloudJournalDecision.state(of: prepared.marker), .ready)
        do { _ = try await CloudDatabaseSaver.deliver(prepared, reference: reference, environment: environment); XCTFail("Lost acknowledgement must remain uncertain") }
        catch { XCTAssertEqual(error as? CloudProviderError, .networkUnavailable) }
        let uncertain = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(CloudJournalDecision.state(of: uncertain.marker), .unresolved)
        for _ in 0..<3 {
            guard case .conflict? = try await CloudDatabaseSaver.deliver(uncertain, reference: reference, environment: environment) else {
                return XCTFail("An uncertain request cannot be redispatched")
            }
        }
        XCTAssertFalse(try PendingUploadQueue.dropIfUnchanged(uncertain))
        let payloadURL = PendingUploadQueue.resolveAppGroupURL(for: try XCTUnwrap(uncertain.marker.intendedPayloadPath))
        XCTAssertEqual(try Data(contentsOf: payloadURL), ciphertext)
        let opened = try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, providerResolver: { _ in nil })
        XCTAssertEqual(opened.data, ciphertext)
        let callCount = await uploads.callCount()
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(PendingUploadQueue.listMarkers(for: reference.id).count, 1)
    }

    func testDeliverySkipsDownloadOnlyForContentIdentifyingRevisionOrDigest() async throws {
        for kind in ["strong", "bound-hash", "weak", "lastmod", "missing", "mismatch", "ftp-digest"] {
            DatabaseListStore.clearAll()
            let revision: String? = switch kind {
            case "strong": "\"strong-tag\""
            case "bound-hash": "W/\"weak-tag\""
            case "weak": "W/\"weak-tag\""
            case "lastmod": "lastmod:unchanged-second"
            case "ftp-digest": "sha256:exact-content-digest"
            default: nil
            }
            let boundHash = kind == "bound-hash" ? FileDigest.sha512(try Data(contentsOf: fixtureURL())).base64EncodedString() : nil
            let reference = try makeCloudReference(remoteRev: revision, remoteContentHash: boundHash)
            let cache = DatabaseListStore.cacheLocation(for: reference)
            let context = try makeDirtySaveContext(cacheURL: cache, entryTitle: "Delivery \(kind)")
            let uploads = UploadRecorder()
            let downloads = UploadRecorder()
            let remote = kind == "weak" || kind == "lastmod" || kind == "mismatch" ? Data("different remote bytes".utf8) : context.currentData
            var environment = makeEnvironment(getMetadata: { _ in
                CloudFileMetadata(modifiedDate: .now, contentHash: boundHash, size: Int64(remote.count), rev: revision)
            }, upload: { _, bytes, rev, _ in
                await uploads.record(data: bytes, expectedRev: rev)
                return CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: Int64(bytes.count), rev: "delivered")
            }, downloadRemoteData: { _ in
                await downloads.record(data: remote, expectedRev: revision)
                return remote
            })
            environment.revisionIdentifiesContent = { _, rev in
                kind == "ftp-digest" ? FTPCloudProvider.shared.revisionIdentifiesContent(rev)
                    : WebDAVCloudProvider.shared.revisionIdentifiesContent(rev)
            }
            let result = try await CloudDatabaseSaver.save(draft: context.draft, reference: reference,
                compositeKey: context.compositeKey, openTimeSHA512: context.openTimeSHA512,
                expectedRev: revision, kdfPolicy: .mainApp, environment: environment)
            guard case .saved = result else { return XCTFail("Local publication must precede delivery") }
            let marker = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
            let delivered = try await CloudDatabaseSaver.deliver(marker, reference: reference, environment: environment)
            let downloadCount = await downloads.callCount()
            let uploadCount = await uploads.callCount()
            XCTAssertEqual(downloadCount, kind == "strong" || kind == "bound-hash" || kind == "ftp-digest" ? 0 : 1, kind)
            if kind == "weak" || kind == "lastmod" || kind == "mismatch" {
                guard case .conflict? = delivered else { return XCTFail("Unchanged weak metadata cannot authorize overwriting different bytes") }
                XCTAssertEqual(uploadCount, 0, kind)
                XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(marker), try Data(contentsOf: cache))
            } else {
                guard case .saved? = delivered else { return XCTFail("Verified byte base permits one delivery") }
                XCTAssertEqual(uploadCount, 1, kind)
            }
        }
    }

    func testJournalTransitionTableRejectsEveryUnlistedEffect() {
        let states: [CloudJournalDecision.State] = [.legacy, .prepared, .ready, .attempting, .confirmed, .recoveryRequired, .invalid]
        let events: [CloudJournalDecision.Event] = [.dispatch, .acknowledged, .rejectedBeforeCommit, .localReconciled]
        for state in states {
            for event in events {
                let expected: CloudJournalDecision.Transition?
                switch (state, event) {
                case (.ready, .dispatch): expected = .init(state: .attempting, effects: [.persist, .upload])
                case (.ready, .acknowledged), (.attempting, .acknowledged): expected = .init(state: .confirmed, effects: [.persist, .publishReference])
                case (.attempting, .rejectedBeforeCommit): expected = .init(state: .ready, effects: [.persist])
                case (.confirmed, .localReconciled): expected = .init(state: .confirmed, effects: [.retire])
                default: expected = nil
                }
                XCTAssertEqual(CloudJournalDecision.transition(from: state, on: event), expected)
            }
        }
    }

    func testConfirmedDeliveryFlushFailureRetainsAndReconcilesWithoutResending() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cache, entryTitle: "Confirmed retained")
        let uploads = UploadRecorder()
        var environment = makeEnvironment(getMetadata: { _ in
            CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: 0, rev: "rev-A")
        }, upload: { _, bytes, rev, _ in
            await uploads.record(data: bytes, expectedRev: rev)
            return CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: Int64(bytes.count), rev: "rev-B")
        })
        environment.queue.postDarwinNotification = {}
        func describe(_ markers: [PendingUploadQueue.StoredMarker]) -> String {
            markers.map { "id=\($0.id) generation=\($0.marker.generation) phase=\(String(describing: $0.marker.isPayloadFinalized)) bindingVersion=\(String(describing: $0.marker.binding?.version)) bindingDatabase=\(String(describing: $0.marker.binding?.databaseID)) bindingOperation=\(String(describing: $0.marker.binding?.operationID)) bindingRecognized=\($0.marker.binding?.isRecognized == true) intendedPath=\(String(describing: $0.marker.intendedPayloadPath)) confirmed=\($0.marker.confirmedAt != nil)" }.joined(separator: "; ")
        }
        func outcomeName(_ result: CloudDatabaseSaver.PendingUploadPushResult?) -> String {
            switch result {
            case .saved?: "saved"
            case .retained?: "retained"
            case .conflict?: "conflict"
            case nil: "nil"
            }
        }
        _ = try await CloudDatabaseSaver.save(draft: context.draft, reference: reference,
            compositeKey: context.compositeKey, openTimeSHA512: context.openTimeSHA512,
            expectedRev: "rev-A", kdfPolicy: .mainApp, environment: environment)
        let marker = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        let installed = try Data(contentsOf: cache)
        let originalRegistry = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        print("isolated delivery initial journal=[\(describe([marker]))] registryHead=\(String(describing: originalRegistry.cloudSyncMetadata?.localHeadOperationID)) registryEpoch=\(String(describing: originalRegistry.cloudSyncMetadata?.keyEpoch))")
        let flush = environment.synchronizeCacheFile
        environment.synchronizeCacheFile = { _ in throw CocoaError(.fileWriteNoPermission) }
        let firstResult = try await CloudDatabaseSaver.deliver(marker, reference: reference, environment: environment)
        let afterFirst = try PendingUploadQueue.readJournal(for: reference.id)
        let registryAfterFirst = DatabaseListStore.databases.first { $0.id == reference.id }
        print("isolated delivery flush result=\(outcomeName(firstResult)) journal=[\(describe(afterFirst))] cacheMatches=\((try? Data(contentsOf: cache)) == installed) registryHead=\(String(describing: registryAfterFirst?.cloudSyncMetadata?.localHeadOperationID)) registryEpoch=\(String(describing: registryAfterFirst?.cloudSyncMetadata?.keyEpoch))")
        guard case .retained? = firstResult else {
            return XCTFail("Observed confirmation cannot retire before cache durability")
        }
        let confirmed = try XCTUnwrap(afterFirst.first)
        XCTAssertEqual(confirmed.id, marker.id)
        XCTAssertNotNil(confirmed.marker.confirmedAt)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(confirmed), installed)
        environment.synchronizeCacheFile = flush
        let secondResult = try await CloudDatabaseSaver.deliver(confirmed, reference: reference, environment: environment)
        let afterSecond = try PendingUploadQueue.readJournal(for: reference.id)
        let registryAfterSecond = DatabaseListStore.databases.first { $0.id == reference.id }
        print("isolated delivery reconciliation result=\(outcomeName(secondResult)) journal=[\(describe(afterSecond))] cacheMatches=\((try? Data(contentsOf: cache)) == installed) registryHead=\(String(describing: registryAfterSecond?.cloudSyncMetadata?.localHeadOperationID)) registryEpoch=\(String(describing: registryAfterSecond?.cloudSyncMetadata?.keyEpoch)) registryRev=\(String(describing: registryAfterSecond?.cloudSyncMetadata?.remoteRev))")
        guard case .saved? = secondResult else {
            return XCTFail("Explicit reconciliation of a confirmed receipt must complete without another upload")
        }
        let calls = await uploads.callCount()
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(afterSecond.isEmpty)
        XCTAssertEqual(registryAfterSecond?.cloudSyncMetadata?.remoteRev, "rev-B")
        XCTAssertEqual(try Data(contentsOf: cache), installed)
    }

    func testJournalDecisionRejectsUncertaintyAndUnknownVersions() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let bytes = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        let marker = try PendingUploadQueue.withCommitLock(for: reference.id) {
            try PendingUploadQueue.prepare(reference: reference, currentData: bytes, intendedData: bytes,
                cacheURL: DatabaseListStore.cacheLocation(for: reference))
        }
        XCTAssertEqual(CloudJournalDecision.state(of: marker.marker), .prepared)
        XCTAssertFalse(CloudJournalDecision.permitsMutation([marker.marker], changingKey: false))
        var finalized = marker
        finalized.marker.openTimeSHA512 = FileDigest.sha512(bytes)
        finalized = try PendingUploadQueue.finalize(finalized)
        XCTAssertEqual(CloudJournalDecision.transition(from: .ready, on: .dispatch)?.effects, [.persist, .upload])
        XCTAssertNil(CloudJournalDecision.transition(from: .attempting, on: .dispatch))
        finalized.marker.journalVersion = 900
        let changed = try PendingUploadQueue.update(finalized)
        XCTAssertEqual(CloudJournalDecision.state(of: changed.marker), .invalid)
        XCTAssertThrowsError(try PendingUploadQueue.readJournal(for: reference.id))
        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, providerResolver: { _ in nil })
        XCTAssertEqual(resolution.data, bytes)
        var published = false
        XCTAssertThrowsError(try DatabaseListStore.withCloudKeyPublication(for: reference, sha512: FileDigest.sha512(bytes), permit: .init(actionID: UUID(), lockCycleID: 0)) { published = true })
        XCTAssertFalse(published)
    }

    func testJournalDecisionAwaitsOnlyOrdinaryUploadAttempts() throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let bytes = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        let prepared = try PendingUploadQueue.withCommitLock(for: reference.id) {
            try PendingUploadQueue.prepare(reference: reference, currentData: bytes, intendedData: bytes,
                cacheURL: DatabaseListStore.cacheLocation(for: reference))
        }.marker
        var ready = prepared
        ready.isPayloadFinalized = true
        var attempting = ready
        attempting.uploadAttemptID = UUID()
        attempting.attemptIsFenced = false
        var fenced = attempting
        fenced.attemptIsFenced = true
        var confirmed = attempting
        confirmed.confirmedAt = .now
        var rekey = attempting
        rekey.keyChange = .init(keyFileBookmarkData: nil, keyFileFilename: nil)
        var recovery = ready
        recovery.requiresLocalRecovery = true
        var legacy = ready
        legacy.journalVersion = nil
        XCTAssertEqual([prepared, ready, attempting, fenced, confirmed, recovery, legacy].map(CloudJournalDecision.state(of:)),
            [.prepared, .ready, .attempting, .ready, .confirmed, .recoveryRequired, .legacy])

        for markers in [[attempting], [attempting, attempting], [attempting, ready], [attempting, confirmed]] {
            XCTAssertFalse(CloudJournalDecision.permitsMutation(markers, changingKey: false))
            XCTAssertTrue(CloudJournalDecision.mutationAwaitsUploadAttempts(markers))
        }
        for markers in [[], [ready], [fenced], [confirmed], [rekey], [attempting, prepared], [attempting, recovery], [attempting, rekey], [attempting, legacy]] {
            XCTAssertFalse(CloudJournalDecision.mutationAwaitsUploadAttempts(markers))
        }

        let live: Set<UUID> = [try XCTUnwrap(attempting.uploadAttemptID)]
        var unregistered = attempting
        unregistered.uploadAttemptID = UUID()
        for markers in [[attempting], [attempting, ready], [attempting, fenced], [attempting, confirmed]] {
            XCTAssertTrue(CloudJournalDecision.permitsMutation(markers, changingKey: false, chainingOnto: live))
        }
        for markers in [[unregistered], [attempting, unregistered], [rekey], [attempting, prepared], [attempting, recovery]] {
            XCTAssertFalse(CloudJournalDecision.permitsMutation(markers, changingKey: false, chainingOnto: live))
        }
        XCTAssertFalse(CloudJournalDecision.permitsMutation([attempting], changingKey: true, chainingOnto: live), "A key change never chains")
    }

    func testCloudRekeyRejectsOldReadEffectsAndKeepsFreshRestoreSemantics() async throws {
        let reference = try makeCloudReference(remoteRev: "rev-A")
        let cache = DatabaseListStore.cacheLocation(for: reference)
        let context = try makeDirtySaveContext(cacheURL: cache, entryTitle: "New key entry")
        let changedKey = try KDBXCrypto.compositeKey(password: "new cloud key", keyFileData: nil)
        let change = PendingUploadQueue.KeyChange(keyFileBookmarkData: nil, keyFileFilename: nil)
        let environment = makeEnvironment(getMetadata: { _ in
            CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: 0, rev: "rev-A")
        }, upload: { _, bytes, _, _ in
            CloudFileMetadata(modifiedDate: .now, contentHash: "new-hash", size: Int64(bytes.count), rev: "rev-B")
        }, downloadRemoteData: { _ in context.currentData })
        let result = try await CloudDatabaseSaver.$keyChange.withValue(change) {
            try await CloudDatabaseSaver.save(draft: context.draft, reference: reference,
                compositeKey: context.compositeKey, openTimeSHA512: context.openTimeSHA512,
                expectedRev: "rev-A", kdfPolicy: .mainApp, newCompositeKey: changedKey, environment: environment)
        }
        guard case .saved(let sha, _, _) = result else { return XCTFail("Expected a confirmed rekey") }
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        XCTAssertEqual(current.cloudSyncMetadata?.keyEpoch, change.epoch)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: current.id).isEmpty)
        let installed = try Data(contentsOf: cache)
        _ = try KDBXParser.parseWithMetaAndHeader(data: installed, compositeKey: changedKey, sessionKey: SymmetricKey(size: .bits256))
        var effects = 0
        XCTAssertThrowsError(try DatabaseListStore.withCloudKeyPublication(for: reference, sha512: context.openTimeSHA512, permit: .init(actionID: UUID(), lockCycleID: 0)) { effects += 1 })
        XCTAssertThrowsError(try DatabaseListStore.cacheDatabaseCopy(context.currentData, for: reference))
        XCTAssertEqual(try Data(contentsOf: cache), installed)
        // A fresh authenticated restore after settlement keeps the original supported behavior.
        try context.currentData.write(to: cache)
        _ = try KDBXParser.parseWithMetaAndHeader(data: context.currentData, compositeKey: context.compositeKey, sessionKey: SymmetricKey(size: .bits256))
        try DatabaseListStore.withCloudKeyPublication(for: current, sha512: context.openTimeSHA512, permit: .init(actionID: UUID(), lockCycleID: 0)) { effects += 1 }
        XCTAssertThrowsError(try DatabaseListStore.withCloudKeyPublication(for: current, sha512: sha, permit: .init(actionID: UUID(), lockCycleID: 0)) { effects += 1 })
        XCTAssertEqual(effects, 1)
    }

    /// Retained backups' bytes, oldest first.
    private func retainedBackups(for reference: DatabaseReference) throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: DatabaseListStore.databaseBackupDirectoryURL(for: reference), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(DatabaseListStore.retainedBackupSuffix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try Data(contentsOf: $0) }
    }

    private func deliverQueuedSave(reference: DatabaseReference, environment: CloudDatabaseSaver.Environment) async throws -> CloudDatabaseSaver.PendingUploadPushResult? {
        let journal = try PendingUploadQueue.readJournal(for: reference.id)
        let stored = try XCTUnwrap(journal.last)
        return try await CloudDatabaseSaver.deliver(stored, reference: reference, environment: environment)
    }

    private func makeEnvironment(
        getMetadata: @escaping @Sendable (DatabaseReference) async throws -> CloudFileMetadata,
        upload: @escaping @Sendable (DatabaseReference, Data, String?, CloudDatabaseSaver.ProgressHandler) async throws -> CloudFileMetadata,
        downloadRemoteData: @escaping @Sendable (DatabaseReference) async throws -> Data = { _ in
            throw TestError.unexpectedRemoteDownload
        },
        now: @escaping @Sendable () -> Date = { .now }
    ) -> CloudDatabaseSaver.Environment {
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = getMetadata
        environment.upload = upload
        environment.downloadRemoteData = downloadRemoteData
        environment.revisionIdentifiesContent = { _, revision in revision?.isEmpty == false }
        environment.now = now
        return environment
    }

    /// `remoteContentHash` defaults to one derived from the revision, which is
    /// what the rev-carrying cases want. The nil-rev cases set it explicitly,
    /// because there the hash is the only thing the divergence gate can use.
    private func makeCloudReference(
        remoteRev: String?,
        remoteContentHash: String? = nil,
        fixtureName: String = "test"
    ) throws -> DatabaseReference {
        let file = CloudFile(
            id: "/Vaults/cloud-save.kdbx",
            name: "cloud-save.kdbx",
            path: "/Vaults/cloud-save.kdbx",
            isFolder: false,
            modifiedDate: Date(timeIntervalSince1970: 100),
            size: 128
        )
        var reference = try! DatabaseListStore.addCloud(
            provider: CloudProviderKind.dropbox.rawValue,
            accountId: "acct-1",
            file: file
        )
        reference.updateCloudSyncMetadata { metadata in
            metadata.remoteContentHash = remoteContentHash ?? remoteRev.map { "remote-hash-\($0)" }
            metadata.remoteModifiedAt = Date(timeIntervalSince1970: 100)
            metadata.remoteRev = remoteRev
        }
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(try Data(contentsOf: fixtureURL(named: fixtureName)), for: reference)
        return reference
    }

    private func makeDirtySaveContext(
        cacheURL: URL,
        entryTitle: String
    ) throws -> CloudSaveContext {
        let currentData = try Data(contentsOf: cacheURL)
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMeta(
            data: currentData,
            password: fixturePassword,
            sessionKey: sessionKey
        )
        let cleanDraft = DatabaseDraft(
            rootGroup: parsed.rootGroup,
            meta: parsed.meta,
            sessionKey: sessionKey
        )
        let parentGroupID = TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup)
        let dirtyDraft = try cleanDraft.apply(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(
                    title: entryTitle,
                    password: "secret-\(entryTitle)"
                )
            )
        )

        return CloudSaveContext(
            draft: dirtyDraft,
            compositeKey: KDBXCrypto.compositeKey(password: fixturePassword),
            openTimeSHA512: FileDigest.sha512(currentData),
            currentData: currentData
        )
    }

    private func fixtureURL(named name: String = "test") throws -> URL {
        try TestDatabaseSupport.fixtureURL(named: name, bundle: Bundle(for: CloudDatabaseSaverTests.self))
    }

    private static func entryTitles(in data: Data, password: String) throws -> Set<String> {
        let parsed = try KDBXParser.parseWithMeta(data: data, password: password, sessionKey: SymmetricKey(size: .bits256))
        return Set(parsed.rootGroup.allEntries.map(\.title))
    }
}

private struct CloudSaveContext {
    let draft: DatabaseDraft
    let compositeKey: SymmetricKey
    let openTimeSHA512: Data
    let currentData: Data
}

private enum TestError: Error {
    case unexpectedRemoteDownload
}

private actor UploadRecorder {
    struct Call: Sendable {
        let data: Data
        let expectedRev: String?
    }

    private var calls: [Call] = []

    func record(data: Data, expectedRev: String?) {
        calls.append(Call(data: data, expectedRev: expectedRev))
    }

    func firstCall() -> Call? {
        calls.first
    }

    func lastCall() -> Call? {
        calls.last
    }

    func callCount() -> Int {
        calls.count
    }
}

private actor RevisionSequence {
    private var revisions: [String]

    init(_ revisions: [String]) {
        self.revisions = revisions
    }

    func next() -> String {
        revisions.count > 1 ? revisions.removeFirst() : revisions[0]
    }
}

private final class TestDateSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [Date]

    init(dates: [Date]) {
        self.dates = dates
    }

    func next() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return dates.removeFirst()
    }
}

/// The remote's current revision, advanced by each scripted upload.
private final class RemoteRevision: @unchecked Sendable {
    private let lock = NSLock()
    private var current: CloudFileMetadata

    init(_ rev: String) {
        current = CloudFileMetadata(modifiedDate: .now, contentHash: "remote-hash-\(rev)", size: 1, rev: rev)
    }

    var metadata: CloudFileMetadata { lock.withLock { current } }

    func store(_ data: Data, as rev: String) -> CloudFileMetadata {
        lock.withLock {
            current = CloudFileMetadata(modifiedDate: .now, contentHash: "remote-hash-\(rev)", size: Int64(data.count), rev: rev)
            return current
        }
    }
}
