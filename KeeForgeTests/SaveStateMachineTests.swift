import KDBXKit
import XCTest
@testable import KeeForge

/// Pins the state and admission tables of `docs/save-state-machine.md` against the production stores.
final class SaveStateMachineTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
    }

    override func tearDown() {
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        super.tearDown()
    }

    // MARK: - Upload delivery

    private enum UploadRecord: CaseIterable {
        case legacyUnidentified, legacyFinalized, prepared, localRecovery, ready, rejected, rebinding, held
        case sending, unresolved, confirmed, readyRekey, sendingRekey, unreadable
    }

    private enum Request: CaseIterable { case ordinarySave, merge, keyChange, removal, removalKeepingCopies }

    /// Each pair starts from its own journal, because an admitted request changes it.
    func testAdmissionBesideEveryQueuedUploadRecord() throws {
        let admitted: [UploadRecord: Set<Request>] = [
            .legacyUnidentified: [],
            .legacyFinalized: [.merge],
            .prepared: [],
            .localRecovery: [],
            .ready: [.ordinarySave, .merge],
            .rejected: [.ordinarySave, .merge],
            .rebinding: [],
            .held: [.ordinarySave, .merge],
            .sending: [.removalKeepingCopies],
            .unresolved: [.merge, .removalKeepingCopies],
            .confirmed: [.ordinarySave],
            .readyRekey: [],
            .sendingRekey: [],
            .unreadable: [],
        ]
        for record in UploadRecord.allCases {
            let expected = try XCTUnwrap(admitted[record], "\(record)")
            for request in Request.allCases {
                let queued = try queue(record)
                XCTAssertEqual(isAdmitted(request, beside: queued), expected.contains(request), "\(request) beside \(record)")
            }
        }
    }

    func testEveryRequestIsAdmittedWithoutQueuedUploads() throws {
        for request in Request.allCases where request != .merge {
            XCTAssertTrue(isAdmitted(request, beside: Queued(reference: try makeCloudReference(), stored: nil)), "\(request)")
        }
    }

    func testOnlyAnOrdinarySaveJoinsALiveUpload() throws {
        for request in Request.allCases {
            var queued = try queue(.sending)
            queued.live = [try XCTUnwrap(queued.stored?.marker.uploadAttemptID)]
            XCTAssertEqual(isAdmitted(request, beside: queued), request == .ordinarySave, "\(request)")
        }
    }

    private func queued(_ state: UploadState, changesKey: Bool = false, isLive: Bool = false) -> SaveAdmission.Queued {
        .init(state: state, changesKey: changesKey, isLive: isLive)
    }

    func testAdmissionRuleBesideEveryUploadState() {
        let ordinary: [UploadState: SaveAdmission] = [
            .ready: .admitted, .confirmed: .admitted, .sending: .waitsForUpload, .unresolved: .waitsForUser,
        ]
        let merge: [UploadState: SaveAdmission] = [.ready: .admitted, .unresolved: .admitted, .legacyFinalized: .admitted]
        for state in UploadState.allCases {
            XCTAssertEqual(SaveAdmission.decide(.ordinarySave, beside: [queued(state)]), ordinary[state] ?? .refused, "\(state)")
            XCTAssertEqual(SaveAdmission.decide(.merge, beside: [queued(state)]), merge[state] ?? .refused, "\(state)")
            XCTAssertEqual(SaveAdmission.decide(.keyChange, beside: [queued(state)]), .refused, "\(state)")
            for request in SaveAdmission.Request.allCases {
                XCTAssertEqual(SaveAdmission.decide(request, beside: [queued(state, changesKey: true)]), .refused, "\(request) beside \(state)")
            }
        }
        let live = queued(.sending, isLive: true)
        XCTAssertEqual(SaveAdmission.decide(.ordinarySave, beside: [live]), .admitted)
        XCTAssertEqual(SaveAdmission.decide(.merge, beside: [live]), .refused)
        XCTAssertEqual(SaveAdmission.decide(.keyChange, beside: [live]), .refused)
    }

    func testAdmissionNamesAWaitOnlyWhenNothingElseIsInTheWay() {
        func ordinary(_ uploads: SaveAdmission.Queued...) -> SaveAdmission { SaveAdmission.decide(.ordinarySave, beside: uploads) }
        let live = queued(.sending, isLive: true), lost = queued(.sending), unresolved = queued(.unresolved)
        XCTAssertEqual(ordinary(), .admitted)
        XCTAssertEqual(ordinary(live, queued(.ready), queued(.confirmed)), .admitted)
        XCTAssertEqual(ordinary(live, lost, queued(.ready)), .waitsForUpload)
        XCTAssertEqual(ordinary(live, unresolved, queued(.ready)), .waitsForUser)
        XCTAssertEqual(ordinary(lost, unresolved), .refused)
        XCTAssertEqual(ordinary(lost, queued(.prepared)), .refused)
        XCTAssertEqual(ordinary(unresolved, queued(.legacyFinalized)), .refused)
    }

    private enum Step: CaseIterable {
        case cacheReplaced, cacheHoldsSomethingElse, legacyPayloadIdentified, preferenceChangeStarted, preferenceChangeSettled
        case dispatched, acknowledged, rejectedBeforeCommit, refusedByPreflight, endedWithoutProof
        case putOnHold, parentConfirmed, keyChangeFoundInCloud, keyChangeMayBeSentAgain

        func event(binding: PendingUploadQueue.JournalBinding) -> UploadEvent {
            let receipt = UploadReceipt(revision: "rev-B", contentHash: nil, date: .now)
            return switch self {
            case .cacheReplaced: .cacheReplaced
            case .cacheHoldsSomethingElse: .cacheHoldsSomethingElse
            case .legacyPayloadIdentified: .legacyPayloadIdentified
            case .preferenceChangeStarted: .preferenceChangeStarted(binding)
            case .preferenceChangeSettled: .preferenceChangeSettled(binding)
            case .dispatched: .dispatched(attempt: UUID(), expectedRevision: "rev-A")
            case .acknowledged: .acknowledged(receipt)
            case .rejectedBeforeCommit: .rejectedBeforeCommit
            case .refusedByPreflight: .refusedByPreflight(.init(issue: .conflict, observedRevision: nil))
            case .endedWithoutProof: .endedWithoutProof(nil)
            case .putOnHold: .putOnHold(.conflict)
            case .parentConfirmed: .parentConfirmed(revision: "rev-B", sha512: Data([1]))
            case .keyChangeFoundInCloud: .keyChangeFoundInCloud(receipt)
            case .keyChangeMayBeSentAgain: .keyChangeMayBeSentAgain(over: "rev-A", sha512: Data([1]))
            }
        }
    }

    func testAnUploadAcceptsOnlyTheListedTransitions() throws {
        let binding = try XCTUnwrap(queue(.ready).stored?.marker.binding)
        let shared: [UploadState: [Step: UploadState]] = [
            .prepared: [.cacheReplaced: .ready, .cacheHoldsSomethingElse: .localRecovery],
            .localRecovery: [.cacheReplaced: .ready],
            .legacyUnidentified: [.legacyPayloadIdentified: .legacyFinalized],
            .ready: [.preferenceChangeStarted: .rebinding, .dispatched: .sending],
            .rebinding: [.preferenceChangeSettled: .ready],
            .sending: [.acknowledged: .confirmed, .rejectedBeforeCommit: .ready, .refusedByPreflight: .ready],
        ]
        let ordinary: [UploadState: [Step: UploadState]] = [.sending: [.endedWithoutProof: .unresolved]]
        let keyChange: [UploadState: [Step: UploadState]] = [
            .ready: [.keyChangeFoundInCloud: .confirmed, .keyChangeMayBeSentAgain: .ready],
            .sending: [.endedWithoutProof: .sending, .keyChangeFoundInCloud: .confirmed, .keyChangeMayBeSentAgain: .ready],
        ]
        for (changingKey, own) in [(false, ordinary), (true, keyChange)] {
            for state in UploadState.allCases {
                let takesFacts = ![.sending, .confirmed, .unreadable].contains(state)
                for step in Step.allCases {
                    let fact = takesFacts && (step == .putOnHold || step == .parentConfirmed) ? state : nil
                    XCTAssertEqual(state.after(step.event(binding: binding), changingKey: changingKey),
                                   shared[state]?[step] ?? own[state]?[step] ?? fact, "\(step) in \(state), key change: \(changingKey)")
                }
            }
        }
    }

    func testAnUploadIsDiscardedMergedAndRemovedOnlyAsListed() {
        let discarded: Set<UploadState> = [.legacyUnidentified, .legacyFinalized, .localRecovery, .ready, .rebinding, .unresolved]
        let merged: Set<UploadState> = [.legacyFinalized, .ready, .unresolved]
        let removed: Set<UploadState> = [.legacyUnidentified, .legacyFinalized, .prepared, .localRecovery, .ready, .rebinding, .confirmed]
        for state in UploadState.allCases {
            XCTAssertEqual(state.canBeDiscarded, discarded.contains(state), "\(state)")
            XCTAssertEqual(state.canBeMerged, merged.contains(state), "\(state)")
            for changingKey in [false, true] {
                XCTAssertEqual(state.canBeRemoved(settled: false, changingKey: changingKey), removed.contains(state), "\(state)")
                XCTAssertEqual(state.canBeRemoved(settled: true, changingKey: changingKey),
                               removed.contains(state) || state == .unresolved || (state == .sending && changingKey), "\(state)")
            }
        }
    }

    func testARecordTakesOnlyTheStepsItsStateAllows() throws {
        let binding = try XCTUnwrap(queue(.ready).stored?.marker.binding)
        for record in UploadRecord.allCases {
            let marker = try XCTUnwrap(queue(record).stored).marker
            for step in Step.allCases where step != .preferenceChangeStarted {
                let event = step.event(binding: binding)
                var changed = marker
                if let next = marker.state.after(event, changingKey: marker.keyChange != nil) {
                    try changed.apply(event)
                    XCTAssertEqual(changed.state, next, "\(step) in \(record)")
                } else {
                    XCTAssertThrowsError(try changed.apply(event), "\(step) in \(record)")
                    XCTAssertEqual(changed, marker)
                }
            }
        }
    }

    /// A drain can run between the cache replacement and finalization and change the record. Finalization must still land
    /// on it, or the interrupted record blocks every later save.
    func testFinalizingReadsWhatADrainWroteMeanwhile() throws {
        let context = try CloudJournalTestContext(reference: makeCloudReference(), install: false)
        var drained = context.stored
        drained.marker.isConflicted = true
        drained.marker.expectedRev = "rev-2"
        _ = try PendingUploadQueue.update(drained)

        var saved = context.stored
        saved.marker.openTimeSHA512 = FileDigest.sha512(context.payload)
        XCTAssertThrowsError(try PendingUploadQueue.update(saved)) {
            XCTAssertEqual($0 as? PendingUploadQueue.UpdateError, .markerChanged)
        }
        let finalized = try PendingUploadQueue.finalize(saved)
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: context.reference.id).map(\.marker), [finalized.marker])
        XCTAssertEqual(finalized.marker.state, .ready)
        XCTAssertEqual(finalized.marker.openTimeSHA512, FileDigest.sha512(context.payload))
        XCTAssertFalse(finalized.marker.isConflicted)
        XCTAssertEqual(finalized.marker.expectedRev, "rev-2")
    }

    func testHeldUploadIsNeverSentAgain() async throws {
        let queued = try queue(.held)
        let stored = try XCTUnwrap(queued.stored)
        XCTAssertEqual(stored.marker.state, .ready)
        XCTAssertEqual(stored.marker.hold, .provider(.conflict))
        let transport = CloudJournalTransport()
        let result = try await CloudDatabaseSaver.deliver(stored, reference: queued.reference,
            environment: XCTUnwrap(queued.context).environment(transport: transport))
        guard case .retained = result else { return XCTFail("A held upload must stay queued") }
        XCTAssertEqual(transport.effects.uploads, [])
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: queued.reference.id).map(\.marker), [stored.marker])
    }

    private struct AfterRestart: Equatable {
        let uploads: Int
        /// Nil once the record is gone.
        let state: UploadState?
    }

    /// No upload is live after a restart, so a drain may send only what was provably never sent, and only once.
    @MainActor
    func testDrainingAfterARestartInEveryUploadStateSendsNothingTwice() async throws {
        let expected: [UploadRecord: AfterRestart] = [
            .legacyUnidentified: .init(uploads: 0, state: .legacyFinalized),
            .legacyFinalized: .init(uploads: 0, state: .legacyFinalized),
            .prepared: .init(uploads: 0, state: .localRecovery),
            .localRecovery: .init(uploads: 0, state: .localRecovery),
            .ready: .init(uploads: 1, state: nil),
            .rejected: .init(uploads: 1, state: nil),
            .rebinding: .init(uploads: 1, state: nil),
            .held: .init(uploads: 0, state: .ready),
            .sending: .init(uploads: 0, state: .unresolved),
            .unresolved: .init(uploads: 0, state: .unresolved),
            .confirmed: .init(uploads: 0, state: nil),
            .readyRekey: .init(uploads: 1, state: nil),
            .sendingRekey: .init(uploads: 0, state: .sending),
            .unreadable: .init(uploads: 0, state: .unreadable),
        ]
        for record in UploadRecord.allCases {
            let queued = try queue(record)
            let context = try XCTUnwrap(queued.context)
            let transport = CloudJournalTransport()
            let drainer = PendingUploadDrainer(environment: context.drainerEnvironment(saver: context.environment(transport: transport)))
            for pass in 1...2 {
                _ = await drainer.drain(databaseId: queued.reference.id)
                let left = PendingUploadQueue.listMarkers(for: queued.reference.id).map { $0.marker.state }
                XCTAssertLessThanOrEqual(left.count, 1, "\(record)")
                XCTAssertEqual(AfterRestart(uploads: transport.effects.uploads.count, state: left.first), expected[record],
                               "\(record), drain \(pass)")
            }
        }
    }

    func testASaveInterruptedAfterItReplacedTheCacheBecomesReady() throws {
        let reference = try makeCloudReference()
        let context = try CloudJournalTestContext(reference: reference, install: false)
        try context.payload.write(to: context.cacheURL)
        try PendingUploadQueue.withCommitLock(for: reference.id) { try PendingUploadQueue.recoverLocalCommits(for: reference.id) }
        let stored = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(stored.marker.state, .ready)
        XCTAssertEqual(try current(reference.id).cloudSyncMetadata?.localHeadOperationID, stored.id)
    }

    /// Literal records in the shape 1.24.0 writes. Re-encoding must keep every field, because a drain rewrites the file.
    func testShippedUploadRecordsKeepTheirStateAndFields() throws {
        let attempt = UUID().uuidString
        let attempting: [String: Any] = ["uploadAttemptID": attempt, "attemptIsFenced": false]
        let rekey: [String: Any] = ["keyChange": ["epoch": UUID().uuidString, "keyFileBookmarkData": digest(7), "keyFileFilename": "example.keyx"]]
        let receipt: [String: Any] = ["confirmedAt": 800_000_100.5, "confirmedRemoteRev": "rev-B", "confirmedRemoteHash": "hash-B"]
        let records: [(String, [String: Any], UploadState)] = [
            ("prepared", ["isPayloadFinalized": false], .prepared),
            ("local recovery", ["isPayloadFinalized": false, "requiresLocalRecovery": true, "isConflicted": true], .localRecovery),
            ("ready", [:], .ready),
            ("rejected", ["uploadAttemptID": attempt, "attemptIsFenced": true], .ready),
            ("held", ["uploadAttemptID": attempt, "attemptIsFenced": true, "isConflicted": true,
                      "uploadRecoveryIssue": ["code": "conflict"], "observedUploadRevision": "rev-C"], .ready),
            ("sending", attempting, .sending),
            ("unresolved", attempting.merging(["attemptOutcomeUnknown": true, "isConflicted": true]) { $1 }, .unresolved),
            ("confirmed", attempting.merging(receipt) { $1 }, .confirmed),
            ("ready rekey", rekey.merging(["isPayloadFinalized": false]) { $1 }, .ready),
            ("sending rekey", rekey.merging(attempting) { $1 }.merging(["isPayloadFinalized": false]) { $1 }, .sending),
            ("merged", ["absorbedOperationIDs": [UUID().uuidString], "predecessorOperationID": UUID().uuidString], .ready),
        ]
        for (name, fields, state) in records {
            let json = shippedMarker().merging(fields) { $1 }
            let marker = try JSONDecoder().decode(PendingUploadQueue.Marker.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(marker.state, state, name)
            let rewritten = try JSONSerialization.jsonObject(with: PendingUploadQueue.Environment.live.encodeMarker(marker))
            XCTAssertEqual(rewritten as? NSDictionary, json as NSDictionary, name)
        }
    }

    // MARK: - Local replacement

    private enum LocalStep: CaseIterable {
        case admitted, replacing, replacingWithNewKey, provenNotReplaced, provenNotReplacedOverEarlier, observedInPlace, confirmedDurable
        case keyPublished, preferenceChangeStarted, preferenceChangeSettled, discardConfirmed, snapshotRemoved, snapshotAndKeyRemoved
        case databaseRemoved, removalWithdrawn

        var event: LocalSaveEvent {
            func admission(_ purpose: PendingLocalSaveStore.Purpose = .ordinarySave) -> PendingLocalSaveStore.Admission {
                .init(operationID: UUID(), purpose: purpose, sources: [], target: target, baseline: bytes(1), observedMasterKeyChangeAt: nil)
            }
            let reference = DatabaseReference(id: UUID(), nickname: nil, filename: "example.kdbx", bookmarkData: nil,
                keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil,
                addedAt: .now, colorTag: nil, legacyKeychainFilename: nil)
            return switch self {
            case .admitted: .admitted(admission())
            case .replacing: .replacing(admission())
            case .replacingWithNewKey: .replacing(admission(.masterKeyChange(nil)))
            case .provenNotReplaced: .provenNotReplaced(restoring: nil)
            case .provenNotReplacedOverEarlier: .provenNotReplaced(restoring: admission())
            case .observedInPlace: .observedInPlace(admission())
            case .confirmedDurable: .confirmedDurable
            case .keyPublished: .keyPublished
            case .preferenceChangeStarted: .preferenceChangeStarted(.init(operationID: UUID(), observation: .init(reference),
                expectedEpochID: nil, expectedAssociationVersion: nil, desired: .init(reference)))
            case .preferenceChangeSettled: .preferenceChangeSettled
            case .discardConfirmed: .discardConfirmed([], revokesWrites: false)
            case .snapshotRemoved: .snapshotRemoved(revokesWrites: false)
            case .snapshotAndKeyRemoved: .snapshotRemoved(revokesWrites: true)
            case .databaseRemoved: .databaseRemoved
            case .removalWithdrawn: .removalWithdrawn
            }
        }
    }

    func testALocalSaveAcceptsOnlyTheListedTransitions() {
        let listed: [LocalSaveState: [LocalStep: LocalSaveState]] = [
            .idle: [.admitted: .admitted, .replacingWithNewKey: .publishingKey, .preferenceChangeStarted: .changingPreference,
                    .databaseRemoved: .removed],
            .admitted: [.replacing: .outcomeUnknown, .provenNotReplaced: .idle, .provenNotReplacedOverEarlier: .installedUnconfirmed],
            .outcomeUnknown: [.provenNotReplaced: .idle, .provenNotReplacedOverEarlier: .installedUnconfirmed,
                              .observedInPlace: .installedUnconfirmed, .confirmedDurable: .idle],
            .installedUnconfirmed: [.admitted: .admitted, .observedInPlace: .installedUnconfirmed, .confirmedDurable: .idle],
            .publishingKey: [.provenNotReplaced: .idle, .keyPublished: .idle],
            .changingPreference: [.preferenceChangeSettled: .idle],
            .retiring: [.snapshotRemoved: .idle, .snapshotAndKeyRemoved: .removed],
            .removed: [.databaseRemoved: .removed, .removalWithdrawn: .idle],
        ]
        for state in LocalSaveState.allCases {
            for step in LocalStep.allCases {
                let expected = step == .discardConfirmed ? .retiring : listed[state]?[step]
                XCTAssertEqual(state.after(step.event), expected, "\(step) in \(state)")
            }
        }
    }

    private enum LocalRequest: CaseIterable { case ordinarySave, merge, keyChange, preference, removal }

    /// Literal `owner.json` records in the shape 1.24.0 writes, as a restart would find them.
    func testAdmissionAfterARestartInEveryShippedLocalState() throws {
        let all = Set(LocalRequest.allCases)
        let witnessed: [String: Any] = ["epoch": epoch(changed: true), "associationVersion": epochID]
        let states: [(name: String, owner: [String: Any], admitted: Set<LocalRequest>)] = [
            ("idle", [:], all),
            ("admitted save", ["operation": ["admitted": ["_0": admission("ordinarySave")]]], []),
            ("admitted merge", ["operation": ["admitted": ["_0": admission("merge")]]], []),
            ("outcome unknown", ["operation": recovery(admission("ordinarySave", ["intendedSHA512": digest(1)]))], []),
            ("installed, unconfirmed", ["operation": recovery(admission("ordinarySave", ["baseline": digest(2),
                "intendedSHA512": digest(1), "knownTarget": ["unconfirmed": ["_0": installed]]]))], [.ordinarySave]),
            ("publishing key", ["operation": recovery(admission(["masterKeyChange": ["_0": association]],
                ["intendedSHA512": digest(2)]))], []),
            ("preference", witnessed.merging(["keyEvidence": evidence(["confirmed": ["_0": installed]]),
                "operation": ["preference": ["_0": preferenceIntent]]]) { $1 }, []),
            ("retiring", ["retirementID": UUID().uuidString, "retiringEntries": [Any]()], []),
            ("removed", ["removed": true], [.removal]),
            ("provisional source", ["sources": [source(eligible: false)]], [.preference]),
            ("eligible source", ["sources": [source(eligible: true)]], [.ordinarySave, .merge, .preference]),
            ("confirmed witness", witnessed.merging(["keyEvidence": evidence(["confirmed": ["_0": installed]])]) { $1 }, all),
            ("unconfirmed witness", witnessed.merging(["keyEvidence": evidence(["unconfirmed": ["_0": installed]])]) { $1 }, all),
            ("planned witness", witnessed.merging(["keyEvidence": evidence(["planned": ["previous": installed,
                "intent": ["operationID": UUID().uuidString, "sha512": digest(3)]]])]) { $1 }, []),
        ]
        for state in states {
            for request in LocalRequest.allCases {
                let id = UUID()
                let record = try writeOwner(state.owner, for: id)
                let isAdmitted = isAdmitted(request, for: id, keyChanged: state.owner["keyEvidence"] != nil)
                XCTAssertEqual(isAdmitted, state.admitted.contains(request), "\(request) after a restart in \(state.name)")
                if !isAdmitted {
                    XCTAssertEqual(try Data(contentsOf: ownerURL(for: id)), record, "A refused \(request) changed \(state.name)")
                }
            }
        }
    }

    func testShippedCertifiedWitnessRetiresWithoutReadingTheDatabaseAgain() throws {
        let id = UUID()
        _ = try writeOwner(["epoch": epoch(changed: true), "associationVersion": epochID,
            "keyEvidence": evidence(["readyToRetire": ["_0": installed]])], for: id)
        XCTAssertNotNil(try PendingLocalSaveStore.recovery(for: id).keyEvidence)
        XCTAssertTrue(isAdmitted(.ordinarySave, for: id, keyChanged: true))
        XCTAssertNil(try PendingLocalSaveStore.recovery(for: id).keyEvidence)
    }

    func testReplacementIsRecordedAsUnknownBeforeItRunsAndOnlyProofReleasesIt() throws {
        let id = UUID()
        let token = try admit(.ordinarySave, for: id, keyChanged: false)
        struct Interrupted: Error {}
        XCTAssertThrowsError(try PendingLocalSaveStore.withWriteAuthorization(for: id, token: token,
            expectedMasterKeyChangeAt: nil, enforcesEpoch: true, isMasterKeyChange: false, association: nil, prepared: nil,
            intendedSHA512: bytes(3), observeTarget: { (target, bytes(1)) }, targetIsSharedCopy: false) { _ in throw Interrupted() }) {
            XCTAssertTrue($0 is Interrupted)
        }
        let unknown = try XCTUnwrap(PendingLocalSaveStore.recovery(for: id).admission)
        XCTAssertEqual(unknown.operationID, token.admission.operationID)
        XCTAssertEqual(unknown.intendedSHA512, bytes(3))
        XCTAssertNil(unknown.knownTarget)
        XCTAssertFalse(isAdmitted(.ordinarySave, for: id, keyChanged: false), "An error after the replacement started proves nothing")
        XCTAssertEqual(PendingLocalSaveStore.releaseAfterProvenNoReplacement(token), .resolved)
        XCTAssertTrue(isAdmitted(.ordinarySave, for: id, keyChanged: false))
    }

    func testReleasedRetryRestoresTheEarlierInstalledSave() throws {
        let id = UUID()
        _ = try writeOwner(["operation": recovery(admission("ordinarySave", ["baseline": digest(2),
            "intendedSHA512": digest(1), "knownTarget": ["unconfirmed": ["_0": installed]]]))], for: id)
        let earlier = try XCTUnwrap(PendingLocalSaveStore.recovery(for: id).admission)
        let retry = try admit(.ordinarySave, for: id, keyChanged: false)
        XCTAssertEqual(retry.admission.previousKnown?.operationID, earlier.operationID)
        XCTAssertEqual(PendingLocalSaveStore.releaseAfterProvenNoReplacement(retry), .resolved)
        XCTAssertEqual(try PendingLocalSaveStore.recovery(for: id).admission, earlier)
    }
}

// MARK: - Upload fixtures

private extension SaveStateMachineTests {
    struct Queued {
        let reference: DatabaseReference
        let stored: PendingUploadQueue.StoredMarker?
        var context: CloudJournalTestContext?
        var live: Set<UUID> = []
    }

    func makeCloudReference() throws -> DatabaseReference {
        // Removal keeps a fence on the remote file, so every case gets its own.
        let path = "/Vaults/\(UUID().uuidString).kdbx"
        let added = try DatabaseListStore.addCloud(provider: CloudProviderKind.webDAV.rawValue, accountId: "acct-1",
            file: CloudFile(id: path, name: "example.kdbx", path: path, isFolder: false, modifiedDate: nil, size: nil))
        try DatabaseListStore.cacheDatabaseCopy(Data("base-ciphertext".utf8), for: added)
        return try current(added.id)
    }

    func current(_ id: UUID) throws -> DatabaseReference {
        try XCTUnwrap(DatabaseListStore.readDatabasesStrict().first { $0.id == id })
    }

    private func queue(_ record: UploadRecord) throws -> Queued {
        let reference = try makeCloudReference()
        let isLegacy = record == .legacyFinalized || record == .legacyUnidentified
        let context = try CloudJournalTestContext(reference: reference,
            install: record != .prepared && record != .localRecovery, legacy: isLegacy,
            keyChange: record == .readyRekey || record == .sendingRekey ? .init(keyFileBookmarkData: nil, keyFileFilename: nil) : nil)
        if record == .legacyFinalized {
            try PendingUploadQueue.withCommitLock(for: reference.id) { try PendingUploadQueue.preserveLegacyPayloads(for: reference) }
        }
        let latest = try current(reference.id)
        var stored = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        let original = stored.marker
        func attempt(fenced: Bool = false) {
            stored.marker.uploadAttemptID = UUID()
            stored.marker.attemptIsFenced = fenced
        }
        switch record {
        case .legacyFinalized, .prepared, .ready, .readyRekey: break
        case .legacyUnidentified: stored.marker.isPayloadFinalized = nil
        case .localRecovery:
            stored.marker.requiresLocalRecovery = true
            stored.marker.isConflicted = true
        case .rejected: attempt(fenced: true)
        case .rebinding:
            var desired = latest
            desired.keyFileFilename = "example.keyx"
            desired.keyFileBookmarkData = Data([7])
            stored.marker.binding = try stored.marker.binding?.authorizingPreferenceChange(from: latest, to: desired, operationID: stored.id)
        case .held:
            attempt(fenced: true)
            stored.marker.uploadRecoveryIssue = .conflict
            stored.marker.isConflicted = true
        case .sending, .sendingRekey: attempt()
        case .unresolved:
            attempt()
            stored.marker.attemptOutcomeUnknown = true
            stored.marker.isConflicted = true
        case .confirmed:
            attempt()
            stored.marker.confirmedRemoteRev = "rev-B"
            stored.marker.confirmedAt = .now
        case .unreadable: stored.marker.journalVersion = 999
        }
        if stored.marker != original { stored = try PendingUploadQueue.update(stored) }
        return Queued(reference: latest, stored: stored, context: context)
    }

    private func isAdmitted(_ request: Request, beside queued: Queued) -> Bool {
        let reference = queued.reference
        switch request {
        case .removal, .removalKeepingCopies:
            return DatabaseListStore.remove(observed: reference, keepingUnconfirmedCloudUploads: request == .removalKeepingCopies,
                liveCloudAttempts: { queued.live }) == .removed
        case .ordinarySave:
            return prepares(queued, liveAttempts: { _ in queued.live })
        case .merge:
            guard let source = queued.stored,
                  CloudJournalDecision.permitsAuthenticatedMergeSource(source, reference: reference) else { return false }
            return prepares(queued, sources: [source])
        case .keyChange:
            return prepares(queued, keyChange: .init(keyFileBookmarkData: nil, keyFileFilename: nil))
        }
    }

    func prepares(_ queued: Queued, keyChange: PendingUploadQueue.KeyChange? = nil, sources: [PendingUploadQueue.StoredMarker]? = nil,
                  liveAttempts: ((Set<UUID>) -> Set<UUID>)? = nil) -> Bool {
        let reference = queued.reference
        let cache = DatabaseListStore.cacheLocation(for: reference)
        return (try? PendingUploadQueue.withCommitLock(for: reference.id) {
            let base = try Data(contentsOf: cache)
            return try PendingUploadQueue.prepare(reference: reference, currentData: base, intendedData: Data("next-ciphertext".utf8),
                cacheURL: cache, keyChange: keyChange, remoteBaseSHA512: sources == nil ? nil : FileDigest.sha512(base),
                authenticatedMergeSources: sources, liveAttempts: liveAttempts)
        }) != nil
    }

    func shippedMarker() -> [String: Any] {
        let database = UUID().uuidString
        let operation = UUID().uuidString
        let baseline: [String: Any] = ["headOperationID": UUID().uuidString, "keyEpoch": UUID().uuidString, "lastMasterKeyChangeAt": 800_000_000.25]
        return ["databaseId": database, "encryptedBytesCacheURL": "cloud-cache/webdav-acct-1/example.kdbx", "openTimeSHA512": digest(1),
            "isPayloadFinalized": true, "generation": 3, "expectedRev": "rev-A", "baseRev": "rev-A", "createdAt": 800_000_050.75,
            "isConflicted": false, "journalVersion": 1, "localCommitBaseline": baseline, "predecessorSHA512": digest(2),
            "remoteBaseSHA512": digest(2), "intendedPayloadSHA512": digest(1),
            "intendedPayloadPath": "pending-uploads/\(database)/\(operation).kdbx", "keyEpoch": UUID().uuidString,
            "binding": ["version": 1, "databaseID": database, "operationID": operation, "provider": "webdav", "accountID": "acct-1",
                        "fileID": "/example.kdbx", "preferenceFingerprint": digest(4), "baseline": baseline] as [String: Any]]
    }
}

// MARK: - Local fixtures

private func bytes(_ value: UInt8) -> Data { Data(repeating: value, count: 64) }
private func digest(_ value: UInt8) -> String { bytes(value).base64EncodedString() }

private let epochID = "0B7E7C0A-6C1D-4B8E-9C55-3D0B8E1F2A01"
private let changedAt = 800_000_000.25
private let target = PendingLocalSaveStore.TargetIdentity(canonicalPath: "/Example/example.kdbx",
    file: .init(device: 1, inode: 20), parent: .init(device: 1, inode: 10))
private var targetJSON: [String: Any] {
    ["canonicalPath": "/Example/example.kdbx", "file": ["device": 1, "inode": 20], "parent": ["device": 1, "inode": 10]]
}
private var installed: [String: Any] { ["target": targetJSON, "sha512": digest(1)] }
private var association: [String: Any] { ["changedAt": changedAt] }
private var preferenceIntent: [String: Any] {
    ["operationID": UUID().uuidString, "expectedEpochID": epochID, "expectedAssociationVersion": epochID,
     "observation": ["databaseID": "", "preference": [String: Any](), "masterKeyChangedAt": changedAt] as [String: Any],
     "desired": ["filename": "example.keyx"]]
}

private func epoch(changed: Bool) -> [String: Any] {
    let known: [String: Any] = changed ? ["_0": changedAt, "_1": epochID] : ["_1": epochID]
    return ["known": known]
}

private func admission(_ purpose: String, _ fields: [String: Any] = [:]) -> [String: Any] {
    admission([purpose: [String: Any]()], fields)
}

private func admission(_ purpose: [String: Any], _ fields: [String: Any] = [:]) -> [String: Any] {
    let defaults: [String: Any] = ["operationID": UUID().uuidString, "purpose": purpose, "sources": [Any](),
        "target": targetJSON, "baseline": digest(1)]
    return defaults.merging(fields) { $1 }
}

private func recovery(_ admission: [String: Any]) -> [String: Any] { ["recoveryRequired": ["_0": admission]] }

private func evidence(_ state: [String: Any]) -> [String: Any] {
    ["epochID": epochID, "association": association, "associationRegistrySHA512": digest(5), "targetState": state]
}

private func source(eligible: Bool) -> [String: Any] {
    let id = UUID().uuidString
    let path = "\(id)/20260101-000000-000000.kdbx"
    let identity: [String: Any] = ["node": ["device": 1, "inode": 30], "mode": 33_188, "size": 128, "modifiedSeconds": 1, "modifiedNanos": 0,
        "changedSeconds": 1, "changedNanos": 0, "birthSeconds": 1, "birthNanos": 0]
    let receipt: [String: Any] = ["relativePath": path, "identity": identity, "parentIdentity": ["device": 1, "inode": 10], "digest": digest(3)]
    let phase: [String: Any] = eligible ? ["eligible": ["_0": receipt]] : ["provisional": [String: Any]()]
    return ["id": id, "relativePath": path, "intendedSHA512": digest(3), "epochID": epochID, "phase": phase]
}

private extension SaveStateMachineTests {
    func ownerURL(for id: UUID) -> URL {
        AppGroupContainer.url.appendingPathComponent("pending-local-save-owners/\(id.uuidString)/owner.json")
    }

    func writeOwner(_ fields: [String: Any], for id: UUID) throws -> Data {
        var owner: [String: Any] = ["version": 1, "removed": false, "epoch": epoch(changed: false), "sources": [Any](),
                                    "operation": ["idle": [String: Any]()]]
        owner.merge(fields) { $1 }
        if var operation = owner["operation"] as? [String: [String: Any]], var intent = operation["preference"]?["_0"] as? [String: Any],
           var observation = intent["observation"] as? [String: Any] {
            observation["databaseID"] = id.uuidString
            intent["observation"] = observation
            operation["preference"] = ["_0": intent]
            owner["operation"] = operation
        }
        let data = try JSONSerialization.data(withJSONObject: owner)
        let url = ownerURL(for: id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        XCTAssertFalse(try PendingLocalSaveStore.recovery(for: id).ownerUnavailable, "The record must decode")
        return data
    }

    func admit(_ purpose: PendingLocalSaveStore.Purpose, for id: UUID, keyChanged: Bool) throws -> PendingLocalSaveStore.Token {
        try PendingLocalSaveStore.admit([], for: id, target: target, baseline: bytes(1),
            masterKeyChangedAt: keyChanged ? Date(timeIntervalSinceReferenceDate: changedAt) : nil, purpose: purpose)
    }

    private func isAdmitted(_ request: LocalRequest, for id: UUID, keyChanged: Bool) -> Bool {
        let date = keyChanged ? Date(timeIntervalSinceReferenceDate: changedAt) : nil
        do {
            switch request {
            case .ordinarySave: _ = try admit(.ordinarySave, for: id, keyChanged: keyChanged)
            case .merge: _ = try admit(.merge, for: id, keyChanged: keyChanged)
            case .keyChange:
                _ = try PendingLocalSaveStore.withWriteAuthorization(for: id, token: nil, expectedMasterKeyChangeAt: date,
                    enforcesEpoch: true, isMasterKeyChange: true,
                    association: .init(bookmarkData: nil, filename: nil, changedAt: .now), prepared: nil,
                    intendedSHA512: bytes(3), observeTarget: { (target, bytes(1)) }, targetIsSharedCopy: false) { _ in }
            case .preference:
                var reference = DatabaseReference(id: id, nickname: nil, filename: "example.kdbx", bookmarkData: nil,
                    keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil,
                    addedAt: .now, colorTag: nil, legacyKeychainFilename: nil)
                reference.lastMasterKeyChangeAt = date
                _ = try PendingLocalSaveStore.capturePreference(.init(reference))
            case .removal: return try PendingLocalSaveStore.revokeForRemoval(id)
            }
            return true
        } catch { return false }
    }
}
