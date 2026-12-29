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
}

/// What happened to a queued save on this device.
enum UploadEvent: CaseIterable, Sendable {
    case cacheReplaced
    /// An interrupted save left the cache holding neither its base nor its result for certain.
    case cacheHoldsSomethingElse
    case legacyPayloadIdentified
    case preferenceChangeStarted
    case preferenceChangeSettled
}

extension UploadState {
    /// The state `event` leads to, or nil when it is refused.
    func after(_ event: UploadEvent) -> UploadState? {
        switch (self, event) {
        case (.prepared, .cacheReplaced), (.localRecovery, .cacheReplaced): .ready
        case (.prepared, .cacheHoldsSomethingElse): .localRecovery
        case (.legacyUnidentified, .legacyPayloadIdentified): .legacyFinalized
        case (.ready, .preferenceChangeStarted): .rebinding
        case (.rebinding, .preferenceChangeSettled): .ready
        default: nil
        }
    }
}
