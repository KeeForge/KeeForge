import CryptoKit
import Foundation
import KDBXKit
import KDBXXML

/// Merges a file the user picked into the open database. `KDBXMerger` decides
/// every record; this refuses a file that is not a copy of the database, makes
/// both sides' attachment refs name one pool, and lists what the merge changes.
///
/// Like the merger it is pure and runs off the main actor: neither input is
/// mutated, and both must be parsed with the same session key.
enum DatabaseFileMerge {
    enum Failure: Error, Equatable, Sendable {
        /// Two databases, not two copies of one.
        case differentDatabase
        /// An attachment's data is missing and a file this merge adds would take its place.
        case attachmentDataMissing
        case attachmentsTooLarge
    }

    struct Change: Identifiable, Hashable, Sendable {
        enum Kind: Hashable, Sendable { case entry, group }

        let kind: Kind
        let id: UUID
        let title: String
        /// The groups it is in, outermost first: before the merge for a removed item, else after it.
        let path: [String]

        /// `path` without the database's own group, unless that is all of it.
        var location: String {
            (path.count > 1 ? Array(path.dropFirst()) : path).joined(separator: " / ")
        }
    }

    struct Changes: Equatable, Sendable {
        var removed: [Change] = []
        var added: [Change] = []
        var updated: [Change] = []
        var moved: [Change] = []
        /// Updated entries whose version here the history limits drop, so only the backup holds it.
        var notKept: [Change] = []
        var historyVersionsAdded = 0
        /// Something no list names, such as a deletion record or an icon, whether or not the lists are empty.
        var hasUnlistedChanges = false

        var isEmpty: Bool {
            removed.isEmpty && added.isEmpty && updated.isEmpty && moved.isEmpty
                && historyVersionsAdded == 0 && !hasUnlistedChanges
        }
    }

    struct Result: Sendable {
        let rootGroup: KPGroup
        let meta: KPMeta
        let binaryPoolFields: [Data]
        let changes: Changes
    }

    static func merge(local: KDBXMerger.Side, remote: KDBXMerger.Side, sessionKey: SymmetricKey) throws -> Result {
        guard isCopy(remote, of: local) else { throw Failure.differentDatabase }

        let remoteTree = remote.rootGroup.deepCopy()
        adoptRecycleBin(of: local, in: remoteTree, remoteMeta: remote.meta)
        let pool = try combinedPool(local: local, remote: remote)
        rewriteAttachmentRefs(in: remoteTree, pool.remoteRefs)

        let outcome = try KDBXMerger.merge(
            local: .init(rootGroup: local.rootGroup, meta: local.meta, binaryPoolFields: pool.fields),
            remote: .init(rootGroup: remoteTree, meta: remote.meta, binaryPoolFields: pool.fields),
            sessionKey: sessionKey
        )
        guard case .merged(let merged) = outcome else { throw Failure.attachmentDataMissing }

        let fields = droppingUnusedAdditions(from: pool.fields, after: local.binaryPoolFields.count, in: merged.rootGroup)
        return Result(
            rootGroup: merged.rootGroup,
            meta: merged.meta,
            binaryPoolFields: fields,
            changes: changes(from: local, to: merged)
        )
    }

    /// Copies share their root group's UUID and, once both hold something, at
    /// least one item. The root alone proves nothing: tools that start every
    /// database from one template give them all the same one.
    private static func isCopy(_ remote: KDBXMerger.Side, of local: KDBXMerger.Side) -> Bool {
        // Both trees hang below a synthetic group, so the database's own root is its child.
        guard let localRoot = local.rootGroup.groups.first, let remoteRoot = remote.rootGroup.groups.first,
              localRoot.id == remoteRoot.id, localRoot.id != KDBXParser.nullUUID else { return false }
        func itemIDs(_ root: KPGroup, _ meta: KPMeta) -> Set<UUID> {
            var ids = Set(meta.deletedObjects.map(\.uuid))
            func visit(_ group: KPGroup) {
                ids.formUnion(group.entries.map(\.id))
                for child in group.groups {
                    ids.insert(child.id)
                    visit(child)
                }
            }
            visit(root)
            return ids
        }
        let localIDs = itemIDs(localRoot, local.meta), remoteIDs = itemIDs(remoteRoot, remote.meta)
        return localIDs.isEmpty || remoteIDs.isEmpty || !localIDs.isDisjoint(with: remoteIDs)
    }

    // MARK: - Recycle Bin

    /// Copies that each created their own Recycle Bin after they split. Left
    /// alone, the other copy's bin would arrive as an ordinary group and its
    /// deleted entries would be live again.
    private static func adoptRecycleBin(of local: KDBXMerger.Side, in remoteTree: KPGroup, remoteMeta: KPMeta) {
        guard let localBin = local.meta.recycleBinUUID, let remoteBin = remoteMeta.recycleBinUUID, localBin != remoteBin,
              group(localBin, in: remoteTree) == nil, group(remoteBin, in: local.rootGroup) == nil else { return }
        group(remoteBin, in: remoteTree)?.id = localBin
    }

    private static func group(_ id: UUID, in root: KPGroup) -> KPGroup? {
        if root.id == id { return root }
        for child in root.groups {
            if let found = group(id, in: child) { return found }
        }
        return nil
    }

    // MARK: - Attachments

    /// The local pool followed by the attachments only the other copy holds,
    /// and where each of the other copy's refs points in it. Local refs keep
    /// their meaning, because entries are only appended.
    private static func combinedPool(
        local: KDBXMerger.Side, remote: KDBXMerger.Side
    ) throws -> (fields: [Data], remoteRefs: [Int: Int]) {
        let localPool = local.binaryPoolFields
        let remotePool = remote.binaryPoolFields
        let remoteRefs = DatabaseDraft.attachmentRefs(in: remote.rootGroup)
        var fields = localPool
        var mapping: [Int: Int] = [:]
        // The first byte of a pool entry is a memory-protection hint, not content.
        var refsByContent = Dictionary(localPool.enumerated().map { ($1.dropFirst(), $0) }, uniquingKeysWith: { first, _ in first })

        for ref in remoteRefs.sorted() where remotePool.indices.contains(ref) {
            let content = remotePool[ref].dropFirst()
            if localPool.indices.contains(ref), localPool[ref].dropFirst() == content {
                // Kept even when an earlier entry has the same bytes, so an unchanged entry stays unchanged.
                mapping[ref] = ref
            } else if let existing = refsByContent[content] {
                mapping[ref] = existing
            } else {
                mapping[ref] = fields.count
                refsByContent[content] = fields.count
                fields.append(remotePool[ref])
            }
        }

        let localDangling = DatabaseDraft.attachmentRefs(in: local.rootGroup).filter { !localPool.indices.contains($0) }
        let remoteDangling = remoteRefs.filter { !remotePool.indices.contains($0) }
        guard localDangling.union(remoteDangling).isDisjoint(with: fields.indices) else {
            throw Failure.attachmentDataMissing
        }
        // A pool that is already larger came from an uncompressed file and stays as it is.
        guard fields.count == localPool.count
                || DatabaseDraft.innerHeaderByteCount(of: fields) <= KDBXContainer.maxDecompressedPayloadSize else {
            throw Failure.attachmentsTooLarge
        }
        return (fields, mapping)
    }

    /// Refs without a mapping stay as they are.
    private static func rewriteAttachmentRefs(in group: KPGroup, _ mapping: [Int: Int]) {
        guard mapping.contains(where: { $0.key != $0.value }) else { return }
        func rewrite(_ entry: inout KPEntry) {
            for index in entry.attachments.indices {
                let ref = entry.attachments[index].ref
                entry.attachments[index].ref = mapping[ref] ?? ref
            }
            for index in entry.history.indices { rewrite(&entry.history[index]) }
        }
        func visit(_ group: KPGroup) {
            for index in group.entries.indices { rewrite(&group.entries[index]) }
            for child in group.groups { visit(child) }
        }
        visit(group)
    }

    /// An attachment of an entry the merge did not keep must not enter the file.
    private static func droppingUnusedAdditions(from fields: [Data], after localCount: Int, in mergedTree: KPGroup) -> [Data] {
        let used = DatabaseDraft.attachmentRefs(in: mergedTree)
        var kept = Array(fields.prefix(localCount))
        var mapping: [Int: Int] = [:]
        for ref in localCount..<fields.count where used.contains(ref) {
            mapping[ref] = kept.count
            kept.append(fields[ref])
        }
        rewriteAttachmentRefs(in: mergedTree, mapping)
        return kept
    }

    // MARK: - Changes

    private struct Item {
        let change: Change
        let parentID: UUID?
        let modified: Date?
        let iconID: UUID?
        let unknownXML: OpaqueXMLNodes
    }

    private struct Key: Hashable {
        let kind: Change.Kind
        let id: UUID
    }

    private static func changes(from local: KDBXMerger.Side, to merged: KDBXMerger.Merged) -> Changes {
        let old = items(in: local.rootGroup)
        let new = items(in: merged.rootGroup)
        var changes = Changes()
        for (key, item) in old where new[key] == nil { changes.removed.append(item.change) }
        for (key, item) in new {
            guard let previous = old[key] else {
                changes.added.append(item.change)
                continue
            }
            if item.modified != previous.modified { changes.updated.append(item.change) }
            if item.parentID != previous.parentID { changes.moved.append(item.change) }
        }
        changes.notKept = changes.updated.filter { $0.kind == .entry && merged.summary.entriesLosingLocalVersion.contains($0.id) }
        for list in [\Changes.removed, \.added, \.updated, \.moved, \.notKept] {
            changes[keyPath: list].sort {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
            }
        }
        changes.historyVersionsAdded = merged.summary.historyItemsAdded
        changes.hasUnlistedChanges = merged.summary.hasChanges
            && (changes.isEmpty || changesMoreThanListed(in: changes, from: local.meta, old, to: merged, new))
        return changes
    }

    /// A listed item's own deletion record and icon are part of its change.
    private static func changesMoreThanListed(
        in changes: Changes, from localMeta: KPMeta, _ old: [Key: Item], to merged: KDBXMerger.Merged, _ new: [Key: Item]
    ) -> Bool {
        let listed = Set((changes.removed + changes.added + changes.updated + changes.moved).map(\.id))
        let records = Set(localMeta.deletedObjects.map(\.uuid)).symmetricDifference(merged.meta.deletedObjects.map(\.uuid))
        let newIcons = Set(merged.meta.customIcons.keys).subtracting(localMeta.customIcons.keys)
        let listedIcons = Set(new.values.filter { listed.contains($0.change.id) }.compactMap(\.iconID))
        return merged.summary.customIconsUpdated > 0
            || !records.isSubset(of: listed)
            || !newIcons.isSubset(of: listedIcons)
            || new.contains { key, item in !listed.contains(key.id) && old[key]?.unknownXML != item.unknownXML }
    }

    private static func items(in root: KPGroup) -> [Key: Item] {
        var items: [Key: Item] = [:]
        func add(_ change: Change, parentID: UUID, modified: Date?, iconID: UUID?, unknownXML: OpaqueXMLNodes) {
            let key = Key(kind: change.kind, id: change.id)
            guard items[key] == nil else { return }
            items[key] = Item(change: change, parentID: parentID, modified: modified.map(KDBXMerger.truncatedToSeconds),
                              iconID: iconID, unknownXML: unknownXML)
        }
        func visit(_ group: KPGroup, path: [String]) {
            for entry in group.entries {
                add(Change(kind: .entry, id: entry.id, title: entry.title, path: path), parentID: group.id,
                    modified: entry.lastModificationTime, iconID: entry.customIconUUID, unknownXML: entry.unknownXML)
            }
            for child in group.groups {
                add(Change(kind: .group, id: child.id, title: child.name, path: path), parentID: group.id,
                    modified: child.lastModificationTime, iconID: child.customIconUUID, unknownXML: child.unknownXML)
                visit(child, path: path + [child.name])
            }
        }
        // The synthetic group's name is not the database's.
        visit(root, path: [])
        return items
    }
}
