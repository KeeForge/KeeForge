import Foundation

/// Merge into Entry…: which entry the source goes into, then what to keep
/// where the two disagree. Holds IDs and choices, and reads
/// entries from the session each time, so a lock leaves no value behind.
@MainActor
@Observable
final class EntryMergeViewModel {
    enum Side {
        case source, target
    }

    /// The entry the merge was started from, whose targets the list shows.
    private let startID: UUID
    let session: DatabaseViewModel
    let id = UUID()

    var searchText = ""

    /// The entry picked from the list. Another pick starts the choices over.
    var pickedID: UUID? {
        didSet {
            guard oldValue != pickedID else { return }
            isSwapped = false
            takingFromSource = []
            concealValues()
            refreshPreview()
        }
    }
    /// Whether the review keeps the entry the merge started from instead of the
    /// picked one. The pick itself stays, because it is what the review is pushed for.
    private var isSwapped = false

    /// The entry that goes to the recycle bin.
    var sourceID: UUID { isSwapped ? pickedID ?? startID : startID }
    /// The entry that stays.
    var targetID: UUID? { isSwapped && pickedID != nil ? startID : pickedID }

    private(set) var takingFromSource: Set<EntryMergeField> = []
    private(set) var preview: EntryMergePreview?
    /// Whether the review shows the two passwords and any protected user name.
    var showsProtectedValues: Bool { isRevealCurrent?() == true }
    /// Set by a reveal. Answers false once the unlock it was granted in ends.
    private var isRevealCurrent: (@MainActor () -> Bool)?
    /// Whether the target's current version will still be in its history.
    private(set) var keepsTargetVersion = false

    @ObservationIgnored let revealAction = EntrySecretAction()
    /// False until `loadTargets()` has an answer.
    private(set) var hasLoadedTargets = false
    private var suggestedIDs: [UUID] = []
    private var otherIDs: [UUID] = []

    init(sourceID: UUID, session: DatabaseViewModel) {
        startID = sourceID
        self.session = session
    }

    func loadTargets() async {
        guard hasLoadedTargets == false else { return }
        (suggestedIDs, otherIDs) = await session.mergeTargets(forEntryID: startID)
        hasLoadedTargets = true
    }

    var source: KPEntry? { session.entry(withID: sourceID) }
    var target: KPEntry? { targetID.flatMap(session.entry(withID:)) }

    var hasTargets: Bool { suggestedIDs.isEmpty == false || otherIDs.isEmpty == false }

    /// Entries with a passkey of their own are missing from the list.
    var omitsPasskeyEntries: Bool {
        session.entry(withID: startID).map(PasskeyCredential.hasStoredData) ?? false
    }

    /// The entries to list. A search drops the grouping and finds what the
    /// app's own search finds.
    var targets: (suggested: [KPEntry], others: [KPEntry]) {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return (suggestedIDs.compactMap(session.entry(withID:)), otherIDs.compactMap(session.entry(withID:)))
        }
        let matches = Dictionary(session.entries(matching: searchText).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ([], (suggestedIDs + otherIDs).compactMap { matches[$0] })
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

    /// Keeps the other entry instead. Clearing the choices leaves a value the
    /// user took in place, since the entry it came from is now the one that stays.
    func swapEntries() {
        guard pickedID != nil else { return }
        isSwapped.toggle()
        takingFromSource = []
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
