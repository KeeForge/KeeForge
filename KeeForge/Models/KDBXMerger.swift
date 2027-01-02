import CryptoKit
import Foundation
import KDBXXML

/// Record-level reconciliation of two parses of the same database, in the style
/// of KeePass 2.x Synchronize / KeePassXC merge.
///
/// Both sides must be parsed with the *same* session key, so protected values
/// graft across without a decrypt/reseal cycle and can be compared in plaintext
/// (`EncryptedValue` ciphertext is nonce-randomized, so equal secrets have
/// unequal sealed bytes).
///
/// The engine is pure: it never mutates either input and the tree it returns
/// aliases neither of them. It has no actor isolation — parsing and comparing
/// secrets belongs off the main actor, so callers run it on a detached task.
///
/// Safety property: when the result cannot be proven lossless the engine
/// declines rather than guessing. Losing sides of entry conflicts land in entry
/// history, so a merge never drops a version the file already held.
enum KDBXMerger {
    /// One parsed side of the merge.
    struct Side: Sendable {
        var rootGroup: KPGroup
        var meta: KPMeta
        /// The side's KDBX4 inner-header binary pool, verbatim
        /// (`KDBXContainer.Header.innerHeaderBinaryFields`); on the local side,
        /// the pool the merged tree will be written with, including files an
        /// unsaved edit appended. Used only for the divergence check: refs are
        /// never renumbered.
        var binaryPoolFields: [Data]

        init(rootGroup: KPGroup, meta: KPMeta, binaryPoolFields: [Data] = []) {
            self.rootGroup = rootGroup
            self.meta = meta
            self.binaryPoolFields = binaryPoolFields
        }
    }

    /// What the merge changed, relative to the local side.
    ///
    /// Every counter is a delta against local, not a count of work done: a
    /// second merge of the same remote must report all zeros (see `hasChanges`),
    /// which is what makes idempotence observable.
    struct Summary: Sendable, Hashable {
        var entriesAdded = 0
        var entriesUpdated = 0
        var entriesMoved = 0
        var groupsAdded = 0
        var groupsUpdated = 0
        var groupsMoved = 0
        var historyItemsAdded = 0
        var deletionsApplied = 0
        /// Tombstones local held that the merge dropped because the object was
        /// edited after its deletion time (edit-after-delete resurrection).
        var tombstonesDropped = 0
        /// Tombstones adopted from remote, so the deletion propagates onward.
        var tombstonesAdded = 0
        var customIconsSpliced = 0
        var customIconsUpdated = 0
        /// Icon references the merge could not satisfy. Cosmetic only — KeePass
        /// and KeePassXC fall back to the default icon — so not a blocker, and
        /// deliberately not a change.
        var danglingIconReferences = 0
        /// Entries that took remote's version while the history limits dropped
        /// the local one, so the merged tree no longer holds it. Deliberately
        /// not a change: every one is also in `entriesUpdated`.
        var entriesLosingLocalVersion: Set<UUID> = []

        var hasChanges: Bool {
            entriesAdded > 0 || entriesUpdated > 0 || entriesMoved > 0
                || groupsAdded > 0 || groupsUpdated > 0 || groupsMoved > 0
                || historyItemsAdded > 0 || deletionsApplied > 0
                || tombstonesDropped > 0 || tombstonesAdded > 0
                || customIconsSpliced > 0 || customIconsUpdated > 0
        }
    }

    /// A freshly built tree and meta that alias neither input.
    struct Merged: Sendable {
        let rootGroup: KPGroup
        let meta: KPMeta
        let summary: Summary
    }

    /// Why a merge could not be proven safe. Remote parse failure and KDBX 3.1
    /// are detected before the engine runs and are not modelled here.
    enum Blocker: Sendable, Hashable {
        /// The two inner-header binary pools differ and something references an
        /// attachment, or local extends remote and a remote ref points into the
        /// extension. KeeForge writes the local side's pool and cannot renumber
        /// refs, so a grafted ref could point at other data.
        case attachmentPoolDivergence
    }

    enum Outcome: Sendable {
        case merged(Merged)
        case declined([Blocker])
    }

    enum MergeError: Error, Equatable {
        /// A protected value would not decrypt under the session key, so the
        /// two sides cannot be compared. Both sides must be parsed with the
        /// same key.
        case protectedValueUnreadable
    }

    /// Merges `remote` into `local`.
    ///
    /// - Returns: `.merged` with a tree/meta pair built for a pristine draft
    ///   save, or `.declined` listing what stopped it.
    /// - Throws: `MergeError` when the two sides cannot be compared.
    static func merge(local: Side, remote: Side, sessionKey: SymmetricKey) throws -> Outcome {
        let declined = blockers(local: local, remote: remote)
        guard declined.isEmpty else { return .declined(declined) }

        let engine = Engine(local: local, remote: remote, sessionKey: sessionKey)
        return .merged(try engine.run())
    }

    // MARK: - Blockers

    private static func blockers(local: Side, remote: Side) -> [Blocker] {
        guard local.binaryPoolFields != remote.binaryPoolFields else { return [] }
        if local.binaryPoolFields.starts(with: remote.binaryPoolFields) {
            // Local only appended (files added in unsaved edits): remote refs
            // below its own count mean the same bytes in the local pool, and
            // ones past the local count stay dangling. A remote ref into the
            // appended range would be handed a local file it never held.
            let appended = remote.binaryPoolFields.count..<local.binaryPoolFields.count
            return attachmentRefs(in: remote.rootGroup).contains(where: appended.contains)
                ? [.attachmentPoolDivergence]
                : []
        }
        guard referencesAttachments(local.rootGroup) || referencesAttachments(remote.rootGroup) else {
            // Divergent pools nothing points into cannot dangle.
            return []
        }
        return [.attachmentPoolDivergence]
    }

    private static func attachmentRefs(in group: KPGroup) -> Set<Int> {
        var refs = Set<Int>()
        for entry in group.allEntries {
            refs.formUnion(entry.attachments.map(\.ref))
            for version in entry.history {
                refs.formUnion(version.attachments.map(\.ref))
            }
        }
        return refs
    }

    private static func referencesAttachments(_ group: KPGroup) -> Bool {
        for entry in group.entries {
            if !entry.attachments.isEmpty { return true }
            if entry.history.contains(where: { !$0.attachments.isEmpty }) { return true }
        }
        return group.groups.contains(where: referencesAttachments)
    }

    // MARK: - Timestamps

    /// KDBX stores whole seconds; anything finer is an artefact of how a value
    /// reached memory and must not decide a conflict.
    static func truncatedToSeconds(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down))
    }

    /// Strictly newer at second granularity. A missing timestamp means "never
    /// happened" and loses to any present one; two missing ones are equal.
    static func isNewer(_ candidate: Date?, than baseline: Date?) -> Bool {
        guard let candidate else { return false }
        guard let baseline else { return true }
        return truncatedToSeconds(candidate) > truncatedToSeconds(baseline)
    }
}

// MARK: - Engine

extension KDBXMerger {
    /// The mutable state of one merge run.
    ///
    /// `KPGroup` is a reference type, so the run works on a deep copy of the
    /// local tree and grafts deep copies of remote subtrees: nothing it touches
    /// is shared with either input.
    private final class Engine {
        let local: Side
        let remote: Side
        let sessionKey: SymmetricKey
        private let deletedIconUUIDs: Set<UUID>

        private let root: KPGroup
        private var meta: KPMeta
        private var summary = Summary()

        /// Live index of the merged tree. Rebuilt nowhere: every structural
        /// change updates it, so lookups stay O(1) as the tree changes shape.
        private var groupsByID: [UUID: KPGroup] = [:]
        private var parentByGroupID: [UUID: KPGroup] = [:]
        private var entryOwnerByID: [UUID: KPGroup] = [:]

        /// Custom-icon references that arrived with remote content in this run.
        private var remoteIconReferences: Set<UUID> = []

        /// Objects grafted from remote during this run. A tombstone that kills
        /// one again leaves the merged tree exactly as local had it, so the
        /// pair cancels instead of counting as two changes — otherwise a
        /// remote that still carries a locally deleted object would report a
        /// change on every merge and never settle.
        private var graftedEntryIDs: Set<UUID> = []
        private var graftedGroupIDs: Set<UUID> = []

        /// Deleted icons that either side modified after the deletion. As in
        /// KeePass's `MergeInCustomIcons`, the later change wins and the
        /// tombstone is dropped.
        private let revivedIconUUIDs: Set<UUID>

        private static func iconsModifiedAfterDeletion(local: KPMeta, remote: KPMeta) -> Set<UUID> {
            let deletions = Dictionary(
                (local.deletedObjects + remote.deletedObjects).map { ($0.uuid, $0.deletionTime) },
                uniquingKeysWith: max
            )
            return Set(deletions.compactMap { uuid, deletedAt in
                let modified = [local, remote].compactMap { side in
                    side.customIcons[uuid] == nil ? nil : CustomIconXML.modificationTime(of: uuid, in: side.unknownXML)
                }.max()
                guard let modified, modified > deletedAt else { return nil }
                return uuid
            })
        }

        init(local: Side, remote: Side, sessionKey: SymmetricKey) {
            self.local = local
            self.remote = remote
            self.sessionKey = sessionKey
            let revivedIcons = Self.iconsModifiedAfterDeletion(local: local.meta, remote: remote.meta)
            self.revivedIconUUIDs = revivedIcons
            self.deletedIconUUIDs = Set((local.meta.deletedObjects + remote.meta.deletedObjects).map(\.uuid))
                .subtracting(revivedIcons)
            self.root = local.rootGroup.deepCopy()
            self.meta = local.meta
        }

        func run() throws -> Merged {
            indexTree()
            mergeGroups()
            try mergeEntries()
            applyDeletions()
            mergeMeta()

            root.recycleBinUUID = meta.recycleBinUUID
            return Merged(rootGroup: root, meta: meta, summary: summary)
        }

        // MARK: Index

        private func indexTree() {
            func visit(_ group: KPGroup, parent: KPGroup?) {
                groupsByID[group.id] = group
                if let parent { parentByGroupID[group.id] = parent }
                for entry in group.entries where entryOwnerByID[entry.id] == nil {
                    entryOwnerByID[entry.id] = group
                }
                for child in group.groups { visit(child, parent: group) }
            }
            visit(root, parent: nil)
        }

        /// The merged-tree group that stands in for a remote parent. Remote's
        /// root maps to local's root even when the two roots carry different
        /// UUIDs.
        private func mergedParent(forRemoteParentID id: UUID) -> KPGroup {
            id == remote.rootGroup.id ? root : (groupsByID[id] ?? root)
        }

        private func isDescendant(_ candidate: KPGroup, of ancestor: KPGroup) -> Bool {
            var cursor: KPGroup? = candidate
            while let group = cursor {
                if group === ancestor { return true }
                cursor = parentByGroupID[group.id]
            }
            return false
        }

        // MARK: Groups

        /// Pre-order over the remote tree, so a group's parent is in place
        /// before the group itself is matched or grafted.
        ///
        /// The remote root's own scalars are deliberately left alone: v1 keeps
        /// local Meta, and the root group is database-level furniture rather
        /// than a record.
        private func mergeGroups() {
            func visit(_ remoteGroup: KPGroup, remoteParent: KPGroup?) {
                if let remoteParent {
                    apply(remoteGroup: remoteGroup, remoteParentID: remoteParent.id)
                }
                for child in remoteGroup.groups { visit(child, remoteParent: remoteGroup) }
            }
            visit(remote.rootGroup, remoteParent: nil)
        }

        private func apply(remoteGroup: KPGroup, remoteParentID: UUID) {
            let targetParent = mergedParent(forRemoteParentID: remoteParentID)

            guard let existing = groupsByID[remoteGroup.id] else {
                // Shallow graft: children arrive through the walk, so an entry
                // or group that also exists elsewhere locally is matched and
                // moved rather than duplicated under a new UUID twin.
                let copy = remoteGroup.deepCopy()
                copy.entries = []
                copy.groups = []
                targetParent.groups.append(copy)
                groupsByID[copy.id] = copy
                parentByGroupID[copy.id] = targetParent
                noteRemoteIconReference(copy.customIconUUID)
                graftedGroupIDs.insert(copy.id)
                summary.groupsAdded += 1
                return
            }

            let adoptsRemoteLocation = KDBXMerger.isNewer(remoteGroup.locationChanged, than: existing.locationChanged)
            let locationXML = adoptsRemoteLocation ? remoteGroup.unknownXML : existing.unknownXML
            let referenceChanged = PreviousParentGroupXML.copying(from: locationXML, into: existing.unknownXML) != existing.unknownXML
            let adoptsRemoteScalars = KDBXMerger.isNewer(remoteGroup.lastModificationTime, than: existing.lastModificationTime)
            if adoptsRemoteScalars {
                adoptScalars(from: remoteGroup, into: existing)
                summary.groupsUpdated += 1
            } else if referenceChanged, parentByGroupID[existing.id] === targetParent {
                summary.groupsUpdated += 1
            }
            existing.unknownXML = PreviousParentGroupXML.copying(from: locationXML, into: existing.unknownXML)

            guard adoptsRemoteLocation else { return }
            existing.locationChanged = remoteGroup.locationChanged

            guard let currentParent = parentByGroupID[existing.id],
                  currentParent !== targetParent,
                  !isDescendant(targetParent, of: existing)
            else { return }

            currentParent.groups.removeAll { $0 === existing }
            targetParent.groups.append(existing)
            parentByGroupID[existing.id] = targetParent
            summary.groupsMoved += 1
        }

        /// The newer side wins the whole group: name, notes, icon, times, and
        /// its preserved XML, which is where `<CustomIconUUID>` and every other
        /// unmodelled group scalar lives. Children and `locationChanged` are
        /// not scalars — they and `<PreviousParentGroup>` follow the move rule.
        private func adoptScalars(from source: KPGroup, into target: KPGroup) {
            target.name = source.name
            target.notes = source.notes
            target.hasNotesElement = source.hasNotesElement
            target.iconID = source.iconID
            target.customIconUUID = source.customIconUUID
            target.tags = source.tags
            target.hasTagsElement = source.hasTagsElement
            target.isExpanded = source.isExpanded
            target.searchingEnabled = source.searchingEnabled
            target.creationTime = source.creationTime
            target.lastModificationTime = source.lastModificationTime
            target.unknownXML = source.unknownXML
            noteRemoteIconReference(source.customIconUUID)
        }

        // MARK: Entries

        private func mergeEntries() throws {
            func visit(_ remoteGroup: KPGroup) throws {
                for remoteEntry in remoteGroup.entries {
                    try apply(remoteEntry: remoteEntry, remoteParentID: remoteGroup.id)
                }
                for child in remoteGroup.groups { try visit(child) }
            }
            try visit(remote.rootGroup)
        }

        private func apply(remoteEntry: KPEntry, remoteParentID: UUID) throws {
            let targetParent = mergedParent(forRemoteParentID: remoteParentID)

            guard let owner = entryOwnerByID[remoteEntry.id],
                  let index = owner.entries.firstIndex(where: { $0.id == remoteEntry.id })
            else {
                targetParent.entries.append(remoteEntry)
                entryOwnerByID[remoteEntry.id] = targetParent
                noteRemoteIconReference(remoteEntry.customIconUUID)
                graftedEntryIDs.insert(remoteEntry.id)
                summary.entriesAdded += 1
                return
            }

            let localEntry = owner.entries[index]
            let remoteWins = KDBXMerger.isNewer(remoteEntry.lastModificationTime, than: localEntry.lastModificationTime)
            let localWins = KDBXMerger.isNewer(localEntry.lastModificationTime, than: remoteEntry.lastModificationTime)
            let sameContent = try hasEqualContent(localEntry, remoteEntry)

            // Entry granularity is deliberate: KeePass rejects field-level
            // merge, so the newer side wins every field at once and the loser's
            // current state is preserved as a history version instead. A side
            // that only added a passkey is the one exception.
            let grafted = remoteWins || localWins
                ? try graftingAddedPasskey(local: localEntry, remote: remoteEntry, remoteWins: remoteWins)
                : nil
            var merged = grafted ?? (remoteWins ? remoteEntry : localEntry)
            merged.id = localEntry.id
            let superseded: [KPEntry] = if grafted != nil {
                [localEntry, remoteEntry]
            } else if !sameContent, remoteWins || localWins {
                [remoteWins ? localEntry : remoteEntry]
            } else {
                []
            }
            merged.history = try mergedHistory(local: localEntry, remote: remoteEntry, superseded: superseded)
            // A grafted passkey keeps both sides' fields, so only a whole-entry replacement can lose one.
            if grafted == nil, remoteWins, !sameContent,
               try !merged.history.contains(where: { try hasEqualContent($0, localEntry) }) {
                summary.entriesLosingLocalVersion.insert(localEntry.id)
            }

            if remoteWins || grafted != nil {
                noteRemoteIconReference(merged.customIconUUID)
                if !sameContent { summary.entriesUpdated += 1 }
            }
            summary.historyItemsAdded += addedHistoryCount(
                from: localEntry.history,
                to: merged.history
            )

            let adoptsRemoteLocation = KDBXMerger.isNewer(remoteEntry.locationChanged, than: localEntry.locationChanged)
            merged.locationChanged = adoptsRemoteLocation ? remoteEntry.locationChanged : localEntry.locationChanged
            let locationXML = adoptsRemoteLocation ? remoteEntry.unknownXML : localEntry.unknownXML
            let referenceChanged = PreviousParentGroupXML.copying(from: locationXML, into: localEntry.unknownXML) != localEntry.unknownXML
            merged.unknownXML = PreviousParentGroupXML.copying(from: locationXML, into: merged.unknownXML)
            if referenceChanged, targetParent === owner, !((remoteWins || grafted != nil) && !sameContent) {
                summary.entriesUpdated += 1
            }

            if adoptsRemoteLocation, targetParent !== owner {
                owner.entries.remove(at: index)
                targetParent.entries.append(merged)
                entryOwnerByID[merged.id] = targetParent
                summary.entriesMoved += 1
            } else {
                owner.entries[index] = merged
            }
        }

        /// The other side's entry with the passkey one side added, or nil when
        /// the usual whole-entry rule applies.
        ///
        /// AutoFill adds a passkey to a copy that can be older than the file,
        /// so its version is the newer one while its other fields are stale.
        /// History proves both halves: the version the passkey was added to
        /// differs in nothing else, and the other side was edited from it. A
        /// side that never held that version is merely behind, and taking its
        /// fields would undo edits.
        private func graftingAddedPasskey(local: KPEntry, remote: KPEntry, remoteWins: Bool) throws -> KPEntry? {
            let localHasPasskey = PasskeyCredential.hasStoredData(in: local)
            guard localHasPasskey != PasskeyCredential.hasStoredData(in: remote) else { return nil }
            let holder = localHasPasskey ? local : remote
            let other = localHasPasskey ? remote : local

            let base = PasskeyCredential.removingStoredData(from: holder)
            let baseline = holder.history
                .filter { !PasskeyCredential.hasStoredData(in: $0) }
                .max { KDBXMerger.isNewer($1.lastModificationTime, than: $0.lastModificationTime) }
            guard let baseline, let baselineKey = historyKey(of: baseline),
                  try hasEqualContent(baseline, base),
                  other.history.contains(where: { historyKey(of: $0) == baselineKey })
            else { return nil }
            // A later version with a passkey behind the other side means it was removed there.
            guard !other.history.contains(where: {
                PasskeyCredential.hasStoredData(in: $0) && KDBXMerger.isNewer($0.lastModificationTime, than: baselineKey)
            }) else { return nil }
            // The passkey is the only difference, and the side that has it already wins.
            if localHasPasskey != remoteWins, try hasEqualContent(other, base) { return nil }

            var grafted = PasskeyCredential.copyingStoredData(from: holder, to: other)
            // Newer than both sides, so a device that still holds either one adopts it.
            grafted.lastModificationTime = [local, remote].compactMap(\.lastModificationTime).max()?.addingTimeInterval(1)
            return grafted
        }

        /// Both sides' versions, one per `LastModificationTime`, oldest first,
        /// plus the current states the merge replaces — then the database's
        /// history limits.
        ///
        /// Local's array order is kept verbatim when the union adds nothing, so
        /// a merge that touches no history does not rewrite a foreign file's
        /// `<History>` bytes.
        private func mergedHistory(
            local localEntry: KPEntry,
            remote remoteEntry: KPEntry,
            superseded: [KPEntry]
        ) throws -> [KPEntry] {
            var keys = Set(localEntry.history.map(historyKey))
            var additions: [KPEntry] = []

            for version in remoteEntry.history where !keys.contains(historyKey(of: version)) {
                keys.insert(historyKey(of: version))
                additions.append(version.cloneForHistory())
            }

            for loser in superseded.map({ $0.cloneForHistory() }) {
                var alreadyStored = keys.contains(historyKey(of: loser))
                if !alreadyStored {
                    // Re-merging the same remote must not stack a second copy
                    // of a version the history already holds under another
                    // timestamp.
                    for stored in localEntry.history + additions {
                        guard try hasEqualContent(stored, loser) else { continue }
                        alreadyStored = true
                        break
                    }
                }
                if !alreadyStored {
                    keys.insert(historyKey(of: loser))
                    additions.append(loser)
                }
            }

            guard !additions.isEmpty else { return localEntry.history }

            // KeePassXC keys its union by timestamp and emits it ascending; the
            // oracle tests compare history order, so match it once history
            // actually merges.
            let union = (localEntry.history.map { $0.cloneForHistory() } + additions)
                .enumerated()
                .sorted { lhs, rhs in
                    switch (lhs.element.lastModificationTime, rhs.element.lastModificationTime) {
                    case let (left?, right?):
                        let leftKey = KDBXMerger.truncatedToSeconds(left)
                        let rightKey = KDBXMerger.truncatedToSeconds(right)
                        return leftKey == rightKey ? lhs.offset < rhs.offset : leftKey < rightKey
                    case (nil, _?): return true
                    case (_?, nil): return false
                    case (nil, nil): return lhs.offset < rhs.offset
                    }
                }
                .map(\.element)

            return EntryHistoryTrimmer.trimmed(union, meta: meta, sessionKey: sessionKey)
        }

        /// Counted after trimming: a version the limits discard again on every
        /// merge is not a change.
        private func addedHistoryCount(from existing: [KPEntry], to merged: [KPEntry]) -> Int {
            let existingKeys = Set(existing.map(historyKey))
            return merged.filter { !existingKeys.contains(historyKey(of: $0)) }.count
        }

        private func historyKey(of entry: KPEntry) -> Date? {
            entry.lastModificationTime.map(KDBXMerger.truncatedToSeconds)
        }

        // MARK: Deletions

        /// Union of both sides' tombstones, deduped by UUID keeping the
        /// earliest deletion time (KeePassXC's rule, and our test oracle),
        /// applied post-order so a group is only judged once its children are.
        private func applyDeletions() {
            var deletionTimes: [UUID: Date] = [:]
            var order: [UUID] = []
            for tombstone in local.meta.deletedObjects + remote.meta.deletedObjects {
                if let existing = deletionTimes[tombstone.uuid] {
                    deletionTimes[tombstone.uuid] = min(existing, tombstone.deletionTime)
                } else {
                    deletionTimes[tombstone.uuid] = tombstone.deletionTime
                    order.append(tombstone.uuid)
                }
            }

            /// An object edited strictly after its deletion time comes back and
            /// takes its tombstone with it; otherwise it dies and the tombstone
            /// stays, so the deletion reaches a third replica.
            func survivesDeletion(id: UUID, lastModificationTime: Date?) -> Bool {
                guard let deletionTime = deletionTimes[id] else { return true }
                guard KDBXMerger.isNewer(lastModificationTime, than: deletionTime) else { return false }
                deletionTimes[id] = nil
                return true
            }

            func visit(_ group: KPGroup) {
                for child in group.groups { visit(child) }

                group.entries.removeAll { entry in
                    guard deletionTimes[entry.id] != nil else { return false }
                    guard !survivesDeletion(id: entry.id, lastModificationTime: entry.lastModificationTime) else {
                        return false
                    }
                    entryOwnerByID[entry.id] = nil
                    recordDeletion(wasGrafted: graftedEntryIDs.contains(entry.id), isGroup: false)
                    return true
                }

                group.groups.removeAll { child in
                    guard deletionTimes[child.id] != nil else { return false }
                    guard !survivesDeletion(id: child.id, lastModificationTime: child.lastModificationTime) else {
                        return false
                    }
                    // A group dies only once it is empty. Content that
                    // outlived the deletion keeps the group alive and takes
                    // the tombstone with it: leaving it in place would delete
                    // the group again the moment a later merge empties it.
                    guard child.entries.isEmpty, child.groups.isEmpty else {
                        deletionTimes[child.id] = nil
                        return false
                    }
                    groupsByID[child.id] = nil
                    parentByGroupID[child.id] = nil
                    recordDeletion(wasGrafted: graftedGroupIDs.contains(child.id), isGroup: true)
                    return true
                }
            }
            visit(root)

            meta.deletedObjects = order.compactMap { uuid in
                guard !revivedIconUUIDs.contains(uuid) else { return nil }
                return deletionTimes[uuid].map { KPDeletedObject(uuid: uuid, deletionTime: $0) }
            }

            let localIDs = Set(local.meta.deletedObjects.map(\.uuid))
            let mergedIDs = Set(meta.deletedObjects.map(\.uuid))
            summary.tombstonesDropped = localIDs.subtracting(mergedIDs).count
            summary.tombstonesAdded = mergedIDs.subtracting(localIDs).count
        }

        /// A deletion is a change only when it removed something local had.
        /// Killing an object this run grafted from remote just undoes the
        /// graft, so the two cancel and the merge settles.
        private func recordDeletion(wasGrafted: Bool, isGroup: Bool) {
            guard wasGrafted else {
                summary.deletionsApplied += 1
                return
            }
            if isGroup {
                summary.groupsAdded -= 1
            } else {
                summary.entriesAdded -= 1
            }
        }

        // MARK: Meta

        private func noteRemoteIconReference(_ uuid: UUID?) {
            guard let uuid else { return }
            remoteIconReferences.insert(uuid)
        }

        /// Local Meta survives the merge except for the two things that would
        /// otherwise leave merged content stranded: a recycle-bin UUID when
        /// local has none (the bin group itself arrives through the tree walk,
        /// and without the UUID nothing would recognize it as a bin), and the
        /// custom icons that merged content points at, copied in through the
        /// same splice the icon editor uses.
        private func mergeMeta() {
            if meta.recycleBinUUID == nil, let remoteBin = remote.meta.recycleBinUUID {
                meta.recycleBin = .group(remoteBin)
            }

            // Icon tombstones must survive a merge with a copy that still
            // references the removed icon, including its stored history.
            let deletedIcons = Dictionary(meta.deletedObjects.filter {
                groupsByID[$0.uuid] == nil && entryOwnerByID[$0.uuid] == nil
            }.map { ($0.uuid, $0.deletionTime) }, uniquingKeysWith: max)
            for uuid in deletedIcons.keys where meta.customIcons[uuid] != nil {
                if let xml = CustomIconXML.deleting(uuid: uuid, from: meta.unknownXML) {
                    meta.unknownXML = xml
                    meta.customIcons.removeValue(forKey: uuid)
                    meta.customIconNames.removeValue(forKey: uuid)
                }
            }
            CustomIconXML.removeReferences(to: deletedIcons, in: root)

            for uuid in revivedIconUUIDs.sorted(by: { $0.uuidString < $1.uuidString }) where meta.customIcons[uuid] == nil {
                guard let imageData = remote.meta.customIcons[uuid],
                      let spliced = CustomIconXML.copying(uuid: uuid, from: remote.meta.unknownXML, to: meta)
                else { continue }
                meta.unknownXML = spliced
                meta.customIcons[uuid] = imageData
                meta.customIconNames[uuid] = remote.meta.customIconNames[uuid]
                summary.customIconsSpliced += 1
            }

            // An icon both sides hold takes the newer KDBX 4.1 rename, as in KeePassXC.
            for uuid in remote.meta.customIcons.keys.sorted(by: { $0.uuidString < $1.uuidString })
            where meta.customIcons[uuid] != nil {
                guard let remoteTime = CustomIconXML.modificationTime(of: uuid, in: remote.meta.unknownXML),
                      remoteTime > CustomIconXML.modificationTime(of: uuid, in: meta.unknownXML) ?? .distantPast,
                      let imageData = remote.meta.customIcons[uuid],
                      let replaced = CustomIconXML.replacing(uuid: uuid, from: remote.meta.unknownXML, in: meta.unknownXML)
                else { continue }
                meta.unknownXML = replaced
                meta.customIcons[uuid] = imageData
                meta.customIconNames[uuid] = remote.meta.customIconNames[uuid]
                summary.customIconsUpdated += 1
            }

            var live: Set<UUID> = []
            func visit(_ group: KPGroup) {
                if let uuid = group.customIconUUID { live.insert(uuid) }
                for entry in group.entries {
                    if let uuid = entry.customIconUUID { live.insert(uuid) }
                }
                for child in group.groups { visit(child) }
            }
            visit(root)

            for uuid in remoteIconReferences.intersection(live).sorted(by: { $0.uuidString < $1.uuidString })
            where meta.customIcons[uuid] == nil {
                guard let imageData = remote.meta.customIcons[uuid],
                      let spliced = CustomIconXML.copying(uuid: uuid, from: remote.meta.unknownXML, to: meta)
                else {
                    // A reference with no icon behind it renders as the default
                    // icon in every client — cosmetic, so it must not cost the
                    // user the merge.
                    summary.danglingIconReferences += 1
                    continue
                }
                meta.unknownXML = spliced
                meta.customIcons[uuid] = imageData
                meta.customIconNames[uuid] = remote.meta.customIconNames[uuid]
                summary.customIconsSpliced += 1
            }
        }

        // MARK: Content equality

        /// Whether two versions of an entry hold the same content.
        ///
        /// Identity, times and history are excluded: they say *which* version
        /// this is, not what it holds. Protected values are compared in
        /// plaintext — sealed bytes carry a fresh nonce each time, so equal
        /// secrets never have equal ciphertext.
        private func hasEqualContent(_ left: KPEntry, _ right: KPEntry) throws -> Bool {
            // Compare the icons that survive the merge, so a deleted icon
            // cannot manufacture another history version on the next merge.
            let lhs = CustomIconXML.entryRemovingReferences(to: deletedIconUUIDs, from: left)
            let rhs = CustomIconXML.entryRemovingReferences(to: deletedIconUUIDs, from: right)
            guard lhs.title == rhs.title,
                  lhs.username == rhs.username,
                  lhs.url == rhs.url,
                  lhs.notes == rhs.notes,
                  lhs.iconID == rhs.iconID,
                  lhs.customIconUUID == rhs.customIconUUID,
                  lhs.tags == rhs.tags,
                  lhs.hasTagsElement == rhs.hasTagsElement,
                  lhs.customFields == rhs.customFields,
                  lhs.orderedCustomFieldKeys(in: Set(lhs.customFields.keys))
                    == rhs.orderedCustomFieldKeys(in: Set(rhs.customFields.keys)),
                  lhs.otpURL == rhs.otpURL,
                  lhs.expires == rhs.expires,
                  sameInstant(lhs.expiryTime, rhs.expiryTime),
                  lhs.protectedStringKeys == rhs.protectedStringKeys,
                  lhs.attachments == rhs.attachments,
                  PreviousParentGroupXML.removing(from: lhs.unknownXML) == PreviousParentGroupXML.removing(from: rhs.unknownXML)
            else { return false }

            guard try plaintext(lhs.password) == plaintext(rhs.password),
                  try plaintext(lhs.passkeyPrivateKey) == plaintext(rhs.passkeyPrivateKey)
            else { return false }

            return try hasEqualTOTP(lhs.totpConfig, rhs.totpConfig)
        }

        private func hasEqualTOTP(_ lhs: TOTPConfig?, _ rhs: TOTPConfig?) throws -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (nil, _), (_, nil): return false
            case let (left?, right?):
                guard left.period == right.period,
                      left.digits == right.digits,
                      left.algorithm == right.algorithm,
                      left.keeOTPSource == right.keeOTPSource,
                      left.keePassSecretField == right.keePassSecretField
                else { return false }
                return try plaintext(left.secret) == plaintext(right.secret)
                    && plaintext(left.decodedSecret) == plaintext(right.decodedSecret)
            }
        }

        private func sameInstant(_ lhs: Date?, _ rhs: Date?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case let (left?, right?):
                return KDBXMerger.truncatedToSeconds(left) == KDBXMerger.truncatedToSeconds(right)
            default: return false
            }
        }

        private func plaintext(_ value: EncryptedValue?) throws -> Data? {
            guard let value else { return nil }
            do {
                return try value.decryptData(using: sessionKey)
            } catch {
                throw MergeError.protectedValueUnreadable
            }
        }
    }
}
