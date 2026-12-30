import Foundation

/// Pure admission and transition policy; storage and provider calls belong to the adapters.
enum CloudJournalDecision {
    static func driveUploadRecoveryIssue(for marker: PendingUploadQueue.Marker) -> CloudSyncIssue? {
        guard marker.binding?.provider == CloudProviderKind.googleDrive.rawValue,
              marker.uploadAttemptID != nil, marker.attemptIsFenced != true,
              marker.confirmedAt == nil else { return nil }
        return marker.uploadRecoveryIssue ?? .uploadResponseLost
    }

    enum Delivery: Equatable { case reconcile, retain, conflict, dispatch }
    struct DeliverySnapshot {
        let stored: PendingUploadQueue.StoredMarker
        let siblings: [PendingUploadQueue.StoredMarker]
        let epoch: UUID?
        let lastMasterKeyChangeAt: Date?
        let payloadMatches: Bool
    }

    static func delivery(_ snapshot: DeliverySnapshot) -> Delivery {
        let marker = snapshot.stored.marker
        let siblings = snapshot.siblings.map(\.marker)
        if marker.binding == nil || marker.binding?.isRecognized != true {
            if marker.uploadAttemptID != nil && marker.confirmedAt == nil && marker.attemptIsFenced != true { return .retain }
            return marker.journalVersion == nil && marker.isPayloadFinalized == true ? .conflict : .retain
        }
        if marker.state == .confirmed { return .reconcile }
        if marker.state == .unresolved { return .conflict }
        if case .provider? = marker.hold { return .retain }
        if siblings.contains(where: {
            $0.keyChange != nil || ($0.uploadAttemptID != nil && $0.confirmedAt == nil && $0.attemptIsFenced != true)
        }) { return .retain }
        if marker.uploadAttemptID == nil, marker.keyChange == nil,
           siblings.contains(where: { $0.isConflicted }) { return .retain }
        if marker.requiresLocalRecovery == true { return .conflict }
        let journal = snapshot.siblings + [snapshot.stored]
        if snapshot.siblings.contains(where: { newer in
            supersededSaves(by: newer, in: journal).contains { $0.id == snapshot.stored.id }
        }) { return .retain }
        if let predecessor = marker.predecessorOperationID, snapshot.siblings.contains(where: { $0.id == predecessor }),
           supersededSaves(by: snapshot.stored, in: journal).isEmpty { return .retain }
        guard marker.isPayloadFinalized == true || marker.keyChange != nil else {
            return marker.isPayloadFinalized == nil ? .conflict : .retain
        }
        guard snapshot.payloadMatches else { return .conflict }
        if marker.keyChange == nil,
           marker.keyEpoch != snapshot.epoch || (marker.keyEpoch == nil && snapshot.lastMasterKeyChangeAt.map { marker.createdAt < $0 } == true) {
            return .conflict
        }
        return marker.state == .ready ? .dispatch : .retain
    }

    /// The queued saves that `newest` replaces, oldest first. Each save is a whole database that holds every change of the one
    /// before it, so only the newest needs to be sent. Empty unless every earlier save of the chain is ready, was never put on
    /// hold and builds on the same cloud file; the chain is then sent in order.
    static func supersededSaves(by newest: PendingUploadQueue.StoredMarker,
                                in journal: [PendingUploadQueue.StoredMarker]) -> [PendingUploadQueue.StoredMarker] {
        guard [.ready, .confirmed].contains(newest.marker.state), newest.marker.hold == nil, newest.marker.keyChange == nil,
              newest.marker.remoteBaseSHA512 != nil else { return [] }
        var chain: [PendingUploadQueue.StoredMarker] = []
        var child = newest
        while let parentID = child.marker.predecessorOperationID, let parent = journal.first(where: { $0.id == parentID }) {
            guard parent.id != newest.id, !chain.contains(where: { $0.id == parent.id }),
                  parent.marker.state == .ready, parent.marker.hold == nil, parent.marker.keyChange == nil,
                  parent.marker.isPayloadFinalized == true, parent.marker.keyEpoch == newest.marker.keyEpoch,
                  parent.marker.remoteBaseSHA512 == newest.marker.remoteBaseSHA512,
                  parent.marker.intendedPayloadSHA512 != nil,
                  parent.marker.intendedPayloadSHA512 == child.marker.predecessorSHA512 else { return [] }
            chain.append(parent)
            child = parent
        }
        return chain.reversed()
    }

    enum Completion: Equatable { case publishKeyEpoch, reconfirmKeyEpoch, restoreHead, restoreDescendant, reject }
    struct CompletionSnapshot {
        let marker: PendingUploadQueue.Marker
        let operationID: UUID
        let head: UUID?
        let epoch: UUID?
        let lastMasterKeyChangeAt: Date?
        let hasVerifiedDescendant: Bool
    }

    static func completion(_ snapshot: CompletionSnapshot) -> Completion {
        let marker = snapshot.marker
        guard marker.state == .confirmed else { return .reject }
        if let change = marker.keyChange {
            if snapshot.epoch == change.epoch {
                return snapshot.head == snapshot.operationID ? .reconfirmKeyEpoch : .reject
            }
            return snapshot.lastMasterKeyChangeAt.map { $0 > marker.createdAt } == true ? .reject : .publishKeyEpoch
        }
        guard marker.keyEpoch == snapshot.epoch,
              !(marker.keyEpoch == nil && snapshot.lastMasterKeyChangeAt.map { marker.createdAt < $0 } == true) else { return .reject }
        if snapshot.head == snapshot.operationID { return .restoreHead }
        return snapshot.hasVerifiedDescendant ? .restoreDescendant : .reject
    }

    static func permitsAuthenticatedMergeSource(_ source: PendingUploadQueue.StoredMarker, reference: DatabaseReference) -> Bool {
        let marker = source.marker
        guard marker.state.canBeMerged, marker.databaseId == reference.id, marker.isPayloadFinalized == true,
              marker.intendedPayloadPath != nil, marker.intendedPayloadSHA512 != nil else { return false }
        if marker.state == .legacyFinalized { return marker.binding == nil }
        return marker.keyEpoch == reference.cloudSyncMetadata?.keyEpoch
            && marker.localCommitBaseline?.hasCompatibleEpoch(reference) == true
            && PendingUploadQueue.hasBoundAuthority(source, reference: reference)
    }

    /// An ordinary save may build on `liveAttempts`, the uploads a running process is still sending.
    static func admission(of request: SaveAdmission.Request, beside journal: [PendingUploadQueue.StoredMarker],
                          liveAttempts: Set<UUID> = []) -> SaveAdmission {
        SaveAdmission.decide(request, beside: journal.map { stored in
            .init(state: stored.marker.state, changesKey: stored.marker.keyChange != nil,
                  isLive: isLiveOrdinaryAttempt(stored.marker, liveAttempts))
        })
    }

    static func isLiveOrdinaryAttempt(_ marker: PendingUploadQueue.Marker, _ liveAttempts: Set<UUID>) -> Bool {
        marker.state == .sending && marker.keyChange == nil && marker.uploadAttemptID.map(liveAttempts.contains) == true
    }

    /// A commit chained onto live attempts must descend from each, so it inherits their remote ancestry and waits for their outcome.
    static func descends(from ancestors: [PendingUploadQueue.StoredMarker], predecessor: PendingUploadQueue.StoredMarker?,
                         journal: [PendingUploadQueue.StoredMarker]) -> Bool {
        var lineage = Set<UUID>()
        var hop = predecessor
        while let current = hop, lineage.insert(current.id).inserted {
            hop = current.marker.predecessorOperationID.flatMap { id in journal.first { $0.id == id } }
        }
        return ancestors.allSatisfy { lineage.contains($0.id) }
    }

    static func trustedBaseUnchanged(
        marker: PendingUploadQueue.Marker, recorded: CloudSyncMetadata, remote: CloudFileMetadata,
        revisionIsContentIdentity: Bool
    ) -> Bool {
        guard marker.state == .ready, marker.uploadAttemptID == nil || marker.attemptIsFenced == true,
              marker.remoteBaseSHA512 != nil else { return false }
        if marker.expectedRev == nil, marker.baseRev == nil { return false }
        if revisionIsContentIdentity, let expected = marker.expectedRev, let rev = remote.rev { return expected == rev }
        if let hash = recorded.remoteContentHash, let observed = remote.contentHash { return hash == observed }
        return false
    }
}
