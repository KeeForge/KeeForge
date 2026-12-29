import Foundation

/// Where one queued cloud save stands; `docs/save-state-machine.md` lists the states and what may follow each.
enum UploadState: CaseIterable, Sendable {
    /// Written before 1.24: the recorded hash may be the base instead of the save.
    case legacyUnidentified
    case legacyFinalized
    case prepared
    case localRecovery
    case ready
    /// Ready, while a key-file preference change is being published.
    case rebinding
    case sending
    /// An ordinary attempt that ended without proof of its outcome. It is never sent again.
    case unresolved
    case confirmed
    /// Not tied to a cloud file this version knows. Kept and listed, never changed.
    case unbound
    case unreadable

    /// Whether another save must wait for this one, or for the user to settle it.
    var blocksOtherSaves: Bool {
        switch self {
        case .prepared, .localRecovery, .rebinding, .sending, .unresolved, .unbound, .unreadable, .legacyUnidentified: true
        case .legacyFinalized, .ready, .confirmed: false
        }
    }

    /// Whether the user may give this save up, keeping its bytes as a backup.
    var canBeDiscarded: Bool {
        switch self {
        case .legacyUnidentified, .legacyFinalized, .localRecovery, .ready, .rebinding, .unresolved: true
        case .prepared, .sending, .confirmed, .unbound, .unreadable: false
        }
    }

    /// Whether a merge may take over this save's content.
    var canBeMerged: Bool {
        switch self {
        case .legacyFinalized, .ready, .unresolved: true
        case .legacyUnidentified, .prepared, .localRecovery, .rebinding, .sending, .confirmed, .unbound, .unreadable: false
        }
    }

    /// Whether the record may be deleted. `settled` means that the user discarded it or a merge took it over.
    func canBeRemoved(settled: Bool, changingKey: Bool) -> Bool {
        switch self {
        case .legacyUnidentified, .legacyFinalized, .prepared, .localRecovery, .ready, .rebinding, .confirmed: true
        case .unresolved: settled
        case .sending: settled && changingKey
        case .unbound, .unreadable: false
        }
    }
}

/// Why an upload waits for the user. It holds back related uploads too.
enum UploadHold: Equatable, Sendable {
    case provider(CloudSyncIssue)
    case conflict
}

/// Proof that the provider stored a save. A validator is nil when none describes exactly the stored bytes.
struct UploadReceipt: Equatable, Sendable {
    let revision: String?
    let contentHash: String?
    let date: Date
}

/// What the provider reported about an upload it did not acknowledge.
struct UploadProblem: Equatable, Sendable {
    let issue: CloudSyncIssue
    let observedRevision: String?
}

/// What happened to a queued save.
enum UploadEvent: Sendable {
    case cacheReplaced
    /// An interrupted save left the cache holding neither its base nor its result for certain.
    case cacheHoldsSomethingElse
    case legacyPayloadIdentified
    case preferenceChangeStarted(PendingUploadQueue.JournalBinding)
    case preferenceChangeSettled(PendingUploadQueue.JournalBinding)

    /// Recorded before the request is sent.
    case dispatched(attempt: UUID, expectedRevision: String?)
    case acknowledged(UploadReceipt)
    /// The provider proved that it stored nothing.
    case rejectedBeforeCommit
    /// The provider's own preflight refused. The user settles it; it is not sent again.
    case refusedByPreflight(UploadProblem)
    case endedWithoutProof(UploadProblem?)

    case putOnHold(UploadHold)
    /// The save this one builds on reached the cloud, so its file is the new base.
    case parentConfirmed(revision: String?, sha512: Data)

    /// The user checked the cloud file of a key change that got no answer.
    case keyChangeFoundInCloud(UploadReceipt)
    case keyChangeMayBeSentAgain(over: String?, sha512: Data)
}

extension UploadState {
    /// The state `event` leads to, or nil when it is refused.
    func after(_ event: UploadEvent, changingKey: Bool) -> UploadState? {
        switch (self, event) {
        case (.prepared, .cacheReplaced), (.localRecovery, .cacheReplaced): .ready
        case (.prepared, .cacheHoldsSomethingElse): .localRecovery
        case (.legacyUnidentified, .legacyPayloadIdentified): .legacyFinalized
        case (.ready, .preferenceChangeStarted): .rebinding
        case (.rebinding, .preferenceChangeSettled): .ready
        case (.ready, .dispatched): .sending
        case (.sending, .acknowledged): .confirmed
        case (.sending, .rejectedBeforeCommit), (.sending, .refusedByPreflight): .ready
        // A key change stays where it is: only the user's check settles it.
        case (.sending, .endedWithoutProof): changingKey ? .sending : .unresolved
        case (.sending, .keyChangeFoundInCloud), (.ready, .keyChangeFoundInCloud): changingKey ? .confirmed : nil
        case (.sending, .keyChangeMayBeSentAgain), (.ready, .keyChangeMayBeSentAgain): changingKey ? .ready : nil
        case (.sending, _), (.confirmed, _), (.unreadable, _): nil
        case (_, .putOnHold), (_, .parentConfirmed): self
        default: nil
        }
    }
}
