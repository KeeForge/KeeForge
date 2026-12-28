import Foundation

/// Merge into Entry…: which entry the source goes into, then what to keep
/// where the two disagree. Holds IDs and choices, never a secret.
@MainActor
@Observable
final class EntryMergeViewModel {
    enum Side {
        case source, target
    }

    let sourceID: UUID
    let session: DatabaseViewModel

    private(set) var suggestedTargets: [KPEntry] = []
    private(set) var otherTargets: [KPEntry] = []
    var searchText = "" {
        didSet {
            if oldValue != searchText { filterTargets() }
        }
    }

    /// The entry that stays. Another pick starts the choices over.
    var targetID: UUID? {
        didSet {
            guard oldValue != targetID else { return }
            takingFromSource = []
            concealValues()
            refreshPreview()
        }
    }
    private(set) var takingFromSource: Set<EntryMergeField> = []
    private(set) var preview: EntryMerge?
    /// Whether the review shows the two passwords and any protected user name.
    var showsProtectedValues: Bool { isRevealCurrent?() == true }
    /// Set by a reveal. Answers false once the unlock it was granted in ends.
    private var isRevealCurrent: (@MainActor () -> Bool)?
    /// Whether the target's current version will still be in its history.
    private(set) var keepsTargetVersion = false

    @ObservationIgnored let revealAction = EntrySecretAction()
    @ObservationIgnored private let allSuggested: [KPEntry]
    @ObservationIgnored private let allOthers: [KPEntry]
    @ObservationIgnored private let searchIndex: EntrySearchIndex

    init(sourceID: UUID, session: DatabaseViewModel) {
        self.sourceID = sourceID
        self.session = session
        let targets = session.mergeTargets(forEntryID: sourceID)
        allSuggested = targets.suggested
        allOthers = session.sortedEntries(targets.others)
        var index = EntrySearchIndex(includesProtectedFields: session.searchesProtectedFields)
        for entry in allSuggested + allOthers {
            index.append(entry, tags: entry.tags)
        }
        searchIndex = index
        filterTargets()
    }

    var source: KPEntry? { session.entry(withID: sourceID) }
    var target: KPEntry? { targetID.flatMap(session.entry(withID:)) }

    var hasTargets: Bool { allSuggested.isEmpty == false || allOthers.isEmpty == false }

    /// Entries with a passkey of their own are missing from the list.
    var omitsPasskeyEntries: Bool {
        source.map(PasskeyCredential.hasStoredData) ?? false
    }

    private func filterTargets() {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            suggestedTargets = allSuggested
            otherTargets = allOthers
            return
        }
        suggestedTargets = []
        otherTargets = searchIndex.entries(matching: searchText)
    }

    // MARK: - Review

    func choice(for field: EntryMergeField) -> Side {
        takingFromSource.contains(field) ? .source : .target
    }

    func choose(_ side: Side, for field: EntryMergeField) {
        switch side {
        case .source: takingFromSource.insert(field)
        case .target: takingFromSource.remove(field)
        }
        refreshPreview()
    }

    var conflicts: [EntryMergeField] { preview?.conflicts ?? [] }

    /// What the target gains besides the fields the user chooses between.
    var additions: [EntryMergeAddition] {
        (preview?.additions ?? []).filter { addition in
            switch addition {
            case .title: conflicts.contains(.title) == false
            case .username: conflicts.contains(.username) == false
            case .password: conflicts.contains(.password) == false
            case .verificationCode: conflicts.contains(.verificationCode) == false
            default: true
            }
        }
    }

    func entry(on side: Side) -> KPEntry? {
        side == .source ? source : target
    }

    /// The text of one side of a conflict, or nil while it is concealed.
    /// A verification code is drawn from its configuration instead.
    func value(of field: EntryMergeField, on side: Side) -> String? {
        guard let entry = entry(on: side) else { return nil }
        switch field {
        case .title:
            return session.fieldReferenceResolution(of: entry.title).value
                ?? (showsProtectedValues ? session.resolvingFieldReferencesIncludingProtectedValues(entry.title) : nil)
        case .username:
            return session.fieldReferenceResolution(of: .username, in: entry).value
                ?? (showsProtectedValues ? session.resolvingFieldReferencesIncludingProtectedValues(entry.username) : nil)
        case .password:
            return showsProtectedValues ? session.resolvedPassword(for: entry) : nil
        case .verificationCode:
            return nil
        }
    }

    /// Whether any conflict has a value only the device-owner gate shows.
    var hasConcealableValues: Bool {
        conflicts.contains { field in
            switch field {
            case .password: true
            case .verificationCode: false
            case .title, .username:
                [Side.source, .target].contains { side in
                    guard let entry = entry(on: side) else { return false }
                    let resolution = field == .title
                        ? session.fieldReferenceResolution(of: entry.title)
                        : session.fieldReferenceResolution(of: .username, in: entry)
                    return resolution == .needsProtectedValue
                }
            }
        }
    }

    @discardableResult
    func toggleProtectedValues() -> Task<Void, Never>? {
        if showsProtectedValues {
            concealValues()
            return nil
        }
        let isCurrent = EntrySecretAction.currentSession(session)
        guard isCurrent() else { return nil }
        guard session.secretAccess.requiresAuthentication else {
            isRevealCurrent = isCurrent
            return nil
        }
        let session = session
        return revealAction.perform(
            authenticate: { try await session.secretAccess.authenticate(reason: String(localized: "View password")) },
            isCurrent: isCurrent,
            disclose: { [weak self] in self?.isRevealCurrent = isCurrent }
        )
    }

    func concealValues() {
        revealAction.invalidate()
        isRevealCurrent = nil
    }

    private func refreshPreview() {
        guard let targetID else {
            preview = nil
            return
        }
        preview = try? session.previewEntryMerge(sourceID: sourceID, targetID: targetID, takingFromSource: takingFromSource)
        keepsTargetVersion = session.restoreKeepsReplacedState(entryID: targetID)
    }

    // MARK: - Merge

    /// A sync or a second tap can recycle either entry while the review is up.
    var canMerge: Bool {
        preview != nil && isMergeable(sourceID) && targetID.map(isMergeable) == true
            && session.state == .unlocked && session.isReadOnly == false && session.isSaving == false
    }

    private func isMergeable(_ entryID: UUID) -> Bool {
        session.entry(withID: entryID) != nil && session.isEntryInRecycleBin(entryID: entryID) == false
    }

    /// Stages the merge and saves it. False when it could not be staged; the
    /// session then presents the reason.
    @discardableResult
    func merge() -> Bool {
        guard canMerge, let targetID else { return false }
        concealValues()
        do {
            try session.mergeEntry(sourceID: sourceID, into: targetID, takingFromSource: takingFromSource)
        } catch {
            session.presentSaveError(error)
            return false
        }
        let session = session
        Task { await session.saveHandlingError() }
        return true
    }
}
