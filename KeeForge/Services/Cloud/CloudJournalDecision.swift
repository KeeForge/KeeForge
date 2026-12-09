import Foundation

/// Pure admission and transition policy; storage and provider calls belong to the adapters.
enum CloudJournalDecision {
    /// `unresolved`: an ordinary attempt that ended without proof of its outcome. It is never sent again;
    /// only an explicit merge or discard retires it.
    enum State: Equatable { case legacy, prepared, ready, attempting, unresolved, confirmed, recoveryRequired, invalid }
    static func driveUploadRecoveryIssue(for marker: PendingUploadQueue.Marker) -> CloudSyncIssue? {
        guard marker.binding?.provider == CloudProviderKind.googleDrive.rawValue,
              marker.uploadAttemptID != nil, marker.attemptIsFenced != true,
              marker.confirmedAt == nil, marker.attemptOutcomeUnknown != true else { return nil }
        return marker.uploadRecoveryIssue ?? .uploadResponseLost
    }

    enum Event { case dispatch, acknowledged, rejectedBeforeCommit, localReconciled }
    enum Effect: Equatable { case persist, upload, publishReference, retire }
    struct Transition: Equatable {
        let state: State
        let effects: [Effect]
    }

    static func state(of marker: PendingUploadQueue.Marker) -> State {
        if let version = marker.journalVersion, version != 1 { return .invalid }
        if let binding = marker.binding, !binding.isRecognized { return .recoveryRequired }
        guard marker.journalVersion != nil else { return .legacy }
        guard marker.binding != nil else { return .recoveryRequired }
        guard marker.intendedPayloadPath != nil, marker.intendedPayloadSHA512 != nil,
              marker.localCommitBaseline != nil else { return .invalid }
        if marker.requiresLocalRecovery == true { return .recoveryRequired }
        if marker.binding?.alternatePreferenceFingerprint != nil { return .recoveryRequired }
        if marker.confirmedAt != nil { return .confirmed }
        if marker.uploadAttemptID != nil && marker.attemptIsFenced != true {
            return marker.attemptOutcomeUnknown == true && marker.keyChange == nil ? .unresolved : .attempting
        }
        if marker.isPayloadFinalized == false && marker.keyChange == nil { return .prepared }
        guard marker.isPayloadFinalized == true || marker.keyChange != nil else { return .invalid }
        return .ready
    }

    static func transition(from state: State, on event: Event) -> Transition? {
        switch (state, event) {
        case (.ready, .dispatch): .init(state: .attempting, effects: [.persist, .upload])
        case (.attempting, .acknowledged), (.ready, .acknowledged): .init(state: .confirmed, effects: [.persist, .publishReference])
        case (.attempting, .rejectedBeforeCommit): .init(state: .ready, effects: [.persist])
        case (.confirmed, .localReconciled): .init(state: .confirmed, effects: [.retire])
        default: nil
        }
    }

    enum Delivery: Equatable { case reconcile, retain, conflict, dispatch }
    struct DeliverySnapshot {
        let marker: PendingUploadQueue.Marker
        let siblings: [PendingUploadQueue.Marker]
        let siblingIDs: Set<UUID>
        let epoch: UUID?
        let lastMasterKeyChangeAt: Date?
        let payloadMatches: Bool
    }

    static func delivery(_ snapshot: DeliverySnapshot) -> Delivery {
        let marker = snapshot.marker
        if marker.binding == nil || marker.binding?.isRecognized != true {
            if marker.uploadAttemptID != nil && marker.confirmedAt == nil && marker.attemptIsFenced != true { return .retain }
            return marker.journalVersion == nil && marker.isPayloadFinalized == true ? .conflict : .retain
        }
        if state(of: marker) == .confirmed { return .reconcile }
        if state(of: marker) == .unresolved { return .conflict }
        if marker.uploadRecoveryIssue != nil { return .retain }
        if snapshot.siblings.contains(where: {
            $0.keyChange != nil || ($0.uploadAttemptID != nil && $0.confirmedAt == nil && $0.attemptIsFenced != true)
        }) { return .retain }
        if marker.uploadAttemptID == nil, marker.keyChange == nil,
           snapshot.siblings.contains(where: { $0.isConflicted }) { return .retain }
        if marker.requiresLocalRecovery == true { return .conflict }
        if let predecessor = marker.predecessorOperationID, snapshot.siblingIDs.contains(predecessor) { return .retain }
        guard marker.isPayloadFinalized == true || marker.keyChange != nil else {
            return marker.isPayloadFinalized == nil ? .conflict : .retain
        }
        guard snapshot.payloadMatches else { return .conflict }
        if marker.keyChange == nil,
           marker.keyEpoch != snapshot.epoch || (marker.keyEpoch == nil && snapshot.lastMasterKeyChangeAt.map { marker.createdAt < $0 } == true) {
            return .conflict
        }
        return transition(from: state(of: marker), on: .dispatch) == nil ? .retain : .dispatch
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
        guard state(of: marker) == .confirmed else { return .reject }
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
        let unresolved = state(of: marker) == .unresolved
        guard marker.databaseId == reference.id, marker.isPayloadFinalized == true,
              marker.confirmedAt == nil, marker.uploadAttemptID == nil || marker.attemptIsFenced == true || unresolved,
              marker.intendedPayloadPath != nil, marker.intendedPayloadSHA512 != nil else { return false }
        if marker.journalVersion == nil && marker.binding == nil { return true }
        return (state(of: marker) == .ready || unresolved) && marker.keyEpoch == reference.cloudSyncMetadata?.keyEpoch
            && marker.localCommitBaseline?.hasCompatibleEpoch(reference) == true
            && PendingUploadQueue.hasBoundAuthority(source, reference: reference)
    }

    /// An ordinary commit may chain onto `liveAttempts`, the attempts the app is still sending; an attempt that ended uncertain still blocks.
    /// A merge (`merging`) is the one commit that may consume unresolved attempts: it writes their content into a new payload.
    static func permitsMutation(
        _ markers: [PendingUploadQueue.Marker], changingKey: Bool, chainingOnto liveAttempts: Set<UUID> = [], merging: Bool = false
    ) -> Bool {
        let blocking = changingKey ? markers : markers.filter {
            !isLiveOrdinaryAttempt($0, liveAttempts) && !(merging && state(of: $0) == .unresolved)
        }
        guard !blocking.contains(where: {
            [.invalid, .prepared, .attempting, .unresolved, .recoveryRequired].contains(state(of: $0)) || $0.keyChange != nil
                || (state(of: $0) == .legacy && $0.isPayloadFinalized != true)
        }) else { return false }
        return !changingKey || markers.isEmpty
    }

    static func isLiveOrdinaryAttempt(_ marker: PendingUploadQueue.Marker, _ liveAttempts: Set<UUID>) -> Bool {
        state(of: marker) == .attempting && marker.keyChange == nil && marker.uploadAttemptID.map(liveAttempts.contains) == true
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

    /// Refused only by ordinary upload attempts outside `liveAttempts`. Admits nothing; it only picks the refusal's message.
    static func mutationAwaitsUploadAttempts(
        _ markers: [PendingUploadQueue.Marker], chainingOnto liveAttempts: Set<UUID> = []
    ) -> Bool {
        let blocking = markers.filter { !isLiveOrdinaryAttempt($0, liveAttempts) }
        let remaining = blocking.filter { state(of: $0) != .attempting || $0.keyChange != nil }
        return remaining.count < blocking.count && permitsMutation(remaining, changingKey: false)
            && !remaining.contains { $0.journalVersion == nil }
    }

    /// Refused only by unresolved attempts, which wait for the user's Merge or Discard in the app.
    static func mutationAwaitsResolution(_ markers: [PendingUploadQueue.Marker]) -> Bool {
        let remaining = markers.filter { state(of: $0) != .unresolved }
        return remaining.count < markers.count && permitsMutation(remaining, changingKey: false)
            && !remaining.contains { $0.journalVersion == nil }
    }

    static func trustedBaseUnchanged(
        marker: PendingUploadQueue.Marker, recorded: CloudSyncMetadata, remote: CloudFileMetadata,
        revisionIsContentIdentity: Bool
    ) -> Bool {
        guard state(of: marker) == .ready, marker.uploadAttemptID == nil || marker.attemptIsFenced == true,
              marker.remoteBaseSHA512 != nil else { return false }
        if marker.expectedRev == nil, marker.baseRev == nil { return false }
        if revisionIsContentIdentity, let expected = marker.expectedRev, let rev = remote.rev { return expected == rev }
        if let hash = recorded.remoteContentHash, let observed = remote.contentHash { return hash == observed }
        return false
    }
}
