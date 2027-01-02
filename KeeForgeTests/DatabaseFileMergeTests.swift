import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// Merge from File's own part of a merge: same-database check, attachment
/// matching, Recycle Bin and change list. Which record wins is `KDBXMergerTests`.
final class DatabaseFileMergeTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    private let databaseID = UUID()
    private let workID = UUID()
    private let alphaID = UUID()
    private let betaID = UUID()
    private var bundle: Bundle { Bundle(for: Self.self) }

    // MARK: - Same database

    func testRefusesAnotherDatabase() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha")])
        let other = makeSide(rootID: UUID(), entries: [entry(betaID, "Beta")])
        XCTAssertThrowsError(try merge(local, other)) {
            XCTAssertEqual($0 as? DatabaseFileMerge.Failure, .differentDatabase)
        }
    }

    /// pykeepass starts every database from one template, so unrelated ones share their root group's UUID.
    func testRefusesAnotherDatabaseWithTheSameRootButNothingInCommon() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha")])
        let other = KDBXMerger.Side(rootGroup: KPGroup(id: KDBXParser.nullUUID, name: "Root", groups: [
            KPGroup(id: databaseID, name: "Passwords", groups: [KPGroup(name: "Work", entries: [entry(betaID, "Beta")])]),
        ]), meta: KPMeta())
        XCTAssertThrowsError(try merge(local, other)) {
            XCTAssertEqual($0 as? DatabaseFileMerge.Failure, .differentDatabase)
        }
        // One deletion record is enough to tell a copy whose shared items are all gone.
        let emptied = KDBXMerger.Side(rootGroup: other.rootGroup, meta: meta(deleted: [alphaID: 5]))
        XCTAssertNoThrow(try merge(local, emptied))
    }

    func testAnEmptyCopyIsAccepted() throws {
        let empty = KDBXMerger.Side(rootGroup: KPGroup(id: KDBXParser.nullUUID, name: "Root", groups: [
            KPGroup(id: databaseID, name: "Passwords"),
        ]), meta: KPMeta())
        let filled = makeSide(entries: [entry(alphaID, "Alpha")])
        XCTAssertEqual(try merge(empty, filled).changes.added.map(\.title), ["Alpha", "Work"])
        XCTAssertTrue(try merge(filled, empty).changes.isEmpty, "Missing without a deletion record is not deleted")
    }

    func testRefusesATreeWithoutADatabaseGroup() {
        let empty = KDBXMerger.Side(rootGroup: KPGroup(id: KDBXParser.nullUUID, name: "Root"), meta: KPMeta())
        XCTAssertThrowsError(try merge(makeSide(entries: []), empty)) {
            XCTAssertEqual($0 as? DatabaseFileMerge.Failure, .differentDatabase)
        }
        XCTAssertThrowsError(try merge(empty, empty)) {
            XCTAssertEqual($0 as? DatabaseFileMerge.Failure, .differentDatabase)
        }
    }

    // MARK: - Attachments

    func testSamePositionButDifferentFilesKeepsBoth() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha", refs: [0])], pool: ["mine"])
        let remote = makeSide(entries: [entry(alphaID, "Alpha"), entry(betaID, "Beta", refs: [0])], pool: ["theirs"])
        let result = try merge(local, remote)
        XCTAssertEqual(try contents(of: alphaID, in: result), ["mine"])
        XCTAssertEqual(try contents(of: betaID, in: result), ["theirs"])
        XCTAssertEqual(result.binaryPoolFields, [field("mine"), field("theirs")])
    }

    func testReorderedPoolReusesTheOpenDatabasesFiles() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha", refs: [0]), entry(betaID, "Beta", refs: [1])], pool: ["one", "two"])
        var newer = entry(alphaID, "Alpha 2", modified: 20, refs: [1, 0])
        newer.history = [entry(alphaID, "Alpha", refs: [1])]
        let remote = makeSide(entries: [newer, entry(betaID, "Beta", refs: [0])], pool: ["two", "one"])
        let result = try merge(local, remote)
        XCTAssertEqual(result.binaryPoolFields, local.binaryPoolFields)
        XCTAssertEqual(try contents(of: alphaID, in: result), ["one", "two"])
        XCTAssertEqual(try contents(of: betaID, in: result), ["two"])
        XCTAssertEqual(try find(alphaID, in: result).history.map { $0.attachments.map(\.ref) }, [[0]])
        XCTAssertEqual(result.changes.updated.map(\.title), ["Alpha 2"])
    }

    func testHistoryOnlyAttachmentIsBroughtAlong() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha", modified: 30)], pool: ["mine"])
        var remoteAlpha = entry(alphaID, "Alpha old", modified: 20)
        remoteAlpha.history = [entry(alphaID, "Alpha older", modified: 5, refs: [1])]
        let remote = makeSide(entries: [remoteAlpha], pool: ["unused", "older file"])
        let result = try merge(local, remote)
        let old = try XCTUnwrap(find(alphaID, in: result).history.first { $0.title == "Alpha older" })
        XCTAssertEqual(old.attachments.map { text(result.binaryPoolFields[$0.ref]) }, ["older file"])
        XCTAssertEqual(result.binaryPoolFields, [field("mine"), field("older file")], "A file nothing refers to stays out")
    }

    func testAttachmentsOfAnEntryTheMergeDoesNotKeepStayOutAndTheRestIsRenumbered() throws {
        // Ghost is deleted here, after its last change in the other copy.
        let ghostID = UUID()
        var local = makeSide(entries: [entry(alphaID, "Alpha")], pool: ["mine"])
        local = .init(rootGroup: local.rootGroup, meta: meta(deleted: [ghostID: 50]), binaryPoolFields: local.binaryPoolFields)
        let remote = makeSide(entries: [entry(ghostID, "Ghost", refs: [0]), entry(betaID, "Beta", refs: [1])], pool: ["ghost file", "beta file"])
        let result = try merge(local, remote)
        XCTAssertEqual(result.changes.added.map(\.title), ["Beta"])
        XCTAssertEqual(result.binaryPoolFields, [field("mine"), field("beta file")])
        XCTAssertEqual(try contents(of: betaID, in: result), ["beta file"])
    }

    func testMemoryProtectionFlagDoesNotMakeAFileDifferent() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha", refs: [0])], pool: ["same"])
        let flagged = Data([0]) + Data("same".utf8)
        let base = makeSide(entries: [entry(alphaID, "Alpha", refs: [0]), entry(betaID, "Beta", refs: [0])])
        let result = try merge(local, .init(rootGroup: base.rootGroup, meta: base.meta, binaryPoolFields: [flagged]))
        XCTAssertEqual(result.binaryPoolFields, [field("same")])
        XCTAssertEqual(result.changes.updated, [])
    }

    func testDuplicatePoolEntriesKeepTheirOwnPositionsSoNothingLooksChanged() throws {
        let side = makeSide(entries: [entry(alphaID, "Alpha", refs: [1])], pool: ["same", "same"])
        let result = try merge(side, side)
        XCTAssertTrue(result.changes.isEmpty)
        XCTAssertEqual(try find(alphaID, in: result).attachments.map(\.ref), [1])
    }

    /// A ref past the end of the pool already has no data. Appending a file must not give it someone else's.
    func testRefusesWhenAnAddedFileWouldFillInForMissingData() throws {
        let broken = makeSide(entries: [entry(alphaID, "Alpha", refs: [1])], pool: ["mine"])
        let adds = makeSide(entries: [entry(alphaID, "Alpha", refs: [1]), entry(betaID, "Beta", refs: [1])], pool: ["mine", "theirs"])
        XCTAssertThrowsError(try merge(broken, adds)) {
            XCTAssertEqual($0 as? DatabaseFileMerge.Failure, .attachmentDataMissing)
        }
        // The other way round: their broken ref would point at one of this database's files.
        let local = makeSide(entries: [entry(alphaID, "Alpha", refs: [1])], pool: ["mine", "also mine"])
        let brokenRemote = makeSide(entries: [entry(betaID, "Beta", refs: [1])], pool: ["mine"])
        XCTAssertThrowsError(try merge(local, brokenRemote)) {
            XCTAssertEqual($0 as? DatabaseFileMerge.Failure, .attachmentDataMissing)
        }
    }

    func testMissingDataOutOfReachStaysAsItIs() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha", refs: [9])], pool: ["mine"])
        let remote = makeSide(entries: [entry(alphaID, "Alpha", refs: [9]), entry(betaID, "Beta", refs: [0])], pool: ["theirs"])
        let result = try merge(local, remote)
        XCTAssertEqual(try find(alphaID, in: result).attachments.map(\.ref), [9])
        XCTAssertEqual(try contents(of: betaID, in: result), ["theirs"])
    }

    func testInputsAreNotMutated() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha", refs: [0])], pool: ["mine"])
        let remote = makeSide(entries: [entry(betaID, "Beta", refs: [0])], pool: ["theirs"])
        _ = try merge(local, remote)
        XCTAssertEqual(remote.rootGroup.allEntries.flatMap(\.attachments).map(\.ref), [0])
        XCTAssertEqual(local.rootGroup.allEntries.map(\.title), ["Alpha"])
    }

    // MARK: - Recycle Bin

    func testEntriesInTheOtherCopysOwnRecycleBinStayDeleted() throws {
        let localBin = UUID(), remoteBin = UUID()
        let local = makeSide(entries: [entry(alphaID, "Alpha")], bin: (localBin, []))
        let remote = makeSide(entries: [], bin: (remoteBin, [entry(alphaID, "Alpha", moved: 40)]))
        let result = try merge(local, remote)
        XCTAssertNil(group(remoteBin, in: result.rootGroup))
        XCTAssertEqual(group(localBin, in: result.rootGroup)?.entries.map(\.id), [alphaID])
        XCTAssertEqual(result.meta.recycleBinUUID, localBin)
        XCTAssertEqual(result.changes.moved.map(\.location), ["Recycle Bin"])
        XCTAssertEqual(result.changes.added, [])
    }

    // MARK: - Changes

    func testNamesEveryKindOfChange() throws {
        let goneID = UUID(), movedID = UUID(), groupID = UUID()
        let local = makeSide(entries: [entry(alphaID, "Alpha"), entry(goneID, "Gone"), entry(movedID, "Mover", moved: 1)])
        let remoteRoot = makeSide(
            entries: [entry(alphaID, "Alpha new", modified: 20)],
            extraGroups: [KPGroup(id: groupID, name: "Bank", entries: [entry(betaID, "Beta"), entry(movedID, "Mover", moved: 30)],
                                  creationTime: time(5), lastModificationTime: time(5), locationChanged: time(5))]
        ).rootGroup
        let result = try merge(local, .init(rootGroup: remoteRoot, meta: meta(deleted: [goneID: 40]), binaryPoolFields: []))
        let changes = result.changes
        XCTAssertEqual(changes.removed, [.init(kind: .entry, id: goneID, title: "Gone", path: ["Passwords", "Work"])])
        XCTAssertEqual(changes.removed.first?.location, "Work")
        XCTAssertEqual(changes.added.map(\.title), ["Bank", "Beta"])
        XCTAssertEqual(changes.added.map(\.kind), [.group, .entry])
        XCTAssertEqual(changes.updated.map(\.title), ["Alpha new"])
        XCTAssertEqual(changes.moved.map { "\($0.title): \($0.location)" }, ["Mover: Bank"])
        XCTAssertEqual(changes.historyVersionsAdded, 1)
        XCTAssertFalse(changes.hasUnlistedChanges)
    }

    func testIdenticalCopiesHaveNothingToMerge() throws {
        let side = makeSide(entries: [entry(alphaID, "Alpha", refs: [0])], pool: ["mine"])
        XCTAssertTrue(try merge(side, side).changes.isEmpty)
    }

    func testAChangeNoListNamesIsStillReported() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha")])
        let remote = KDBXMerger.Side(rootGroup: local.rootGroup, meta: meta(deleted: [UUID(): 40]), binaryPoolFields: [])
        let changes = try merge(local, remote).changes
        XCTAssertTrue(changes.hasUnlistedChanges)
        XCTAssertFalse(changes.isEmpty)
    }

    /// A deletion record or icon of a listed item is part of that item's change; any other is announced beside the lists.
    func testAChangeNoListNamesIsReportedBesideListedChanges() throws {
        let iconID = UUID()
        func iconMeta(modified: TimeInterval) throws -> KPMeta {
            var meta = KPMeta()
            let xml = try XCTUnwrap(CustomIconXML.adding(uuid: iconID, imageData: Data([1]), to: meta))
            meta.unknownXML = try XCTUnwrap(CustomIconXML.renaming(uuid: iconID, to: "Icon", at: time(modified), in: xml))
            meta.customIcons[iconID] = Data([1])
            return meta
        }
        let local = makeSide(entries: [entry(alphaID, "Alpha")])
        var withIcon = entry(betaID, "Beta")
        withIcon.customIconUUID = iconID
        let added = makeSide(entries: [entry(alphaID, "Alpha"), withIcon]).rootGroup

        let record = try merge(local, .init(rootGroup: added, meta: meta(deleted: [UUID(): 40]))).changes
        XCTAssertEqual(record.added.map(\.title), ["Beta"])
        XCTAssertTrue(record.hasUnlistedChanges)

        let ownIcon = try merge(local, .init(rootGroup: added, meta: iconMeta(modified: 5))).changes
        XCTAssertEqual(ownIcon.added.map(\.title), ["Beta"])
        XCTAssertFalse(ownIcon.hasUnlistedChanges)

        let newerIcon = try merge(.init(rootGroup: local.rootGroup, meta: iconMeta(modified: 5)),
                                  .init(rootGroup: added, meta: iconMeta(modified: 9))).changes
        XCTAssertEqual(newerIcon.added.map(\.title), ["Beta"])
        XCTAssertTrue(newerIcon.hasUnlistedChanges)
    }

    func testMergingTheSameFileAgainChangesNothing() throws {
        let local = makeSide(entries: [entry(alphaID, "Alpha", refs: [0])], pool: ["mine"])
        let remote = makeSide(entries: [entry(alphaID, "Alpha 2", modified: 20, refs: [0]), entry(betaID, "Beta", refs: [0])], pool: ["theirs"])
        let first = try merge(local, remote)
        let second = try merge(.init(rootGroup: first.rootGroup, meta: first.meta, binaryPoolFields: first.binaryPoolFields), remote)
        XCTAssertTrue(second.changes.isEmpty)
        XCTAssertEqual(second.binaryPoolFields, first.binaryPoolFields)
    }

    /// The history limits can drop the version this database has now; the review must name the entry.
    func testNamesEntriesWhoseCurrentVersionTheHistoryLimitsDrop() throws {
        func review(_ meta: KPMeta, newerVersions: Int) throws -> (titles: [String], notKept: [UUID]) {
            let local = makeSide(entries: [entry(alphaID, "Mine", modified: 10)])
            var theirs = entry(alphaID, "Theirs", modified: 60)
            theirs.history = (0..<newerVersions).map { entry(alphaID, "Theirs \($0)", modified: 20 + Double($0)) }
            let result = try merge(.init(rootGroup: local.rootGroup, meta: meta), makeSide(entries: [theirs]))
            return (try find(alphaID, in: result).history.map(\.title), result.changes.notKept.map(\.id))
        }
        let kept = try review(KPMeta(), newerVersions: 9)
        XCTAssertTrue(kept.titles.contains("Mine"))
        XCTAssertEqual(kept.notKept, [])

        let overTheLimit = try review(KPMeta(), newerVersions: 10)
        XCTAssertFalse(overTheLimit.titles.contains("Mine"))
        XCTAssertEqual(overTheLimit.notKept, [alphaID])

        var historyOff = KPMeta()
        historyOff.historyMaxItems = 0
        XCTAssertEqual(try review(historyOff, newerVersions: 0).notKept, [alphaID])
    }

    func testAVersionThatOnlyTheOtherCopyLosesIsNotNamed() throws {
        var historyOff = KPMeta()
        historyOff.historyMaxItems = 0
        let local = makeSide(entries: [entry(alphaID, "Mine", modified: 60), entry(betaID, "Same", modified: 10)])
        let remote = makeSide(entries: [entry(alphaID, "Theirs", modified: 10), entry(betaID, "Same", modified: 60)])
        XCTAssertEqual(try merge(.init(rootGroup: local.rootGroup, meta: historyOff), remote).changes.notKept, [])
    }

    // MARK: - Real files

    /// KeePassXC wrote both copies, and only one has an attachment, which the merger alone declines.
    func testMergesCopiesWithDivergedAttachmentsAndReopens() throws {
        let local = try mergeFixture("attachment-divergence", "local")
        let remote = try mergeFixture("attachment-divergence", "remote")
        let remoteFiles = attachmentContents(in: remote.opened.rootGroup, pool: remote.side.binaryPoolFields)
        XCTAssertFalse(remoteFiles.isEmpty)

        let result = try merge(local.side, remote.side)
        var header = local.opened.header
        header.innerHeaderBinaryFields = result.binaryPoolFields
        let key = try KDBXCrypto.compositeKey(password: "testpassword123", keyFileData: nil)
        let written = try KDBXWriter.write(rootGroup: result.rootGroup, meta: result.meta, compositeKey: key, header: header,
                                           sessionKey: sessionKey, kdfPolicy: .mainApp)
        let reopened = try KDBXParser.parse(data: written, compositeKey: key, sessionKey: sessionKey, kdfPolicy: .mainApp)
        try KDBXTreeAssertions.assertTreesEqual((result.rootGroup, result.meta), (reopened.rootGroup, reopened.meta), sessionKey: sessionKey)
        let files = attachmentContents(in: reopened.rootGroup, pool: reopened.header.innerHeaderBinaryFields)
        for (key, content) in remoteFiles { XCTAssertEqual(files[key], content, "Lost or changed: \(key)") }
    }

    /// Every merge scenario gives the same tree as the merger alone wherever that one accepts it.
    func testAgreesWithTheMergerOnEveryScenario() throws {
        let root = try XCTUnwrap(bundle.url(forResource: "Merge", withExtension: nil))
        let scenarios = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.contains(".") }
        XCTAssertGreaterThan(scenarios.count, 10)
        for scenario in scenarios {
            let local = try mergeFixture(scenario, "local").side
            let remote = try mergeFixture(scenario, "remote").side
            guard case .merged(let expected) = try KDBXMerger.merge(local: local, remote: remote, sessionKey: sessionKey) else { continue }
            let result = try merge(local, remote)
            try KDBXTreeAssertions.assertTreesEqual((expected.rootGroup, expected.meta), (result.rootGroup, result.meta), sessionKey: sessionKey)
            XCTAssertEqual(result.changes.isEmpty, !expected.summary.hasChanges, scenario)
            XCTAssertEqual(result.changes.added.filter { $0.kind == .entry }.count, expected.summary.entriesAdded, scenario)
            XCTAssertEqual(result.changes.removed.count, expected.summary.deletionsApplied, scenario)
            XCTAssertEqual(result.changes.updated.filter { $0.kind == .entry }.count, expected.summary.entriesUpdated, scenario)
            XCTAssertEqual(result.changes.moved.filter { $0.kind == .entry }.count, expected.summary.entriesMoved, scenario)
        }
    }

    // MARK: - Helpers

    private func merge(_ local: KDBXMerger.Side, _ remote: KDBXMerger.Side) throws -> DatabaseFileMerge.Result {
        try DatabaseFileMerge.merge(local: local, remote: remote, sessionKey: sessionKey)
    }

    private func time(_ offset: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + offset) }
    private func field(_ content: String) -> Data { Data([1]) + Data(content.utf8) }
    private func text(_ field: Data) -> String { String(decoding: field.dropFirst(), as: UTF8.self) }

    private func meta(deleted: [UUID: TimeInterval]) -> KPMeta {
        var meta = KPMeta()
        meta.deletedObjects = deleted.map { KPDeletedObject(uuid: $0.key, deletionTime: time($0.value)) }
        return meta
    }

    private func entry(_ id: UUID, _ title: String, modified: TimeInterval = 10, moved: TimeInterval? = nil, refs: [Int] = []) -> KPEntry {
        var entry = KPEntry(id: id, title: title, creationTime: time(0), lastModificationTime: time(modified),
                            locationChanged: moved.map(time))
        entry.attachments = refs.enumerated().map { KPAttachment(name: "file-\($0.offset).txt", ref: $0.element, insertionIndex: $0.offset) }
        return entry
    }

    private func makeSide(rootID: UUID? = nil, entries: [KPEntry], pool: [String] = [], bin: (UUID, [KPEntry])? = nil,
                          extraGroups: [KPGroup] = []) -> KDBXMerger.Side {
        func group(_ id: UUID, _ name: String, entries: [KPEntry] = [], groups: [KPGroup] = []) -> KPGroup {
            KPGroup(id: id, name: name, entries: entries, groups: groups, creationTime: time(0), lastModificationTime: time(0), locationChanged: time(0))
        }
        var groups = [group(workID, "Work", entries: entries)] + extraGroups
        if let bin { groups.append(group(bin.0, "Recycle Bin", entries: bin.1)) }
        let root = KPGroup(id: KDBXParser.nullUUID, name: "Root", groups: [group(rootID ?? databaseID, "Passwords", groups: groups)],
                           recycleBinUUID: bin?.0)
        return .init(rootGroup: root, meta: KPMeta(recycleBin: bin.map { .group($0.0) }), binaryPoolFields: pool.map(field))
    }

    private func group(_ id: UUID, in root: KPGroup) -> KPGroup? {
        root.id == id ? root : root.groups.lazy.compactMap { self.group(id, in: $0) }.first
    }

    private func find(_ id: UUID, in result: DatabaseFileMerge.Result) throws -> KPEntry {
        try XCTUnwrap(result.rootGroup.allEntries.first { $0.id == id })
    }

    private func contents(of id: UUID, in result: DatabaseFileMerge.Result) throws -> [String] {
        try find(id, in: result).attachments.map { text(result.binaryPoolFields[$0.ref]) }
    }

    private func mergeFixture(_ scenario: String, _ name: String) throws -> (opened: KDBXParser.Opened, side: KDBXMerger.Side) {
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "kdbx", subdirectory: "Merge/\(scenario)"))
        let opened = try KDBXParser.parse(data: Data(contentsOf: url),
                                          compositeKey: KDBXCrypto.compositeKey(password: "testpassword123", keyFileData: nil),
                                          sessionKey: sessionKey, kdfPolicy: .mainApp)
        return (opened, .init(rootGroup: opened.rootGroup, meta: opened.meta, binaryPoolFields: opened.header.innerHeaderBinaryFields))
    }

    /// Every version's attachments by entry, version time and name.
    private func attachmentContents(in root: KPGroup, pool: [Data]) -> [String: Data] {
        var contents: [String: Data] = [:]
        for entry in root.allEntries {
            for version in [entry] + entry.history {
                for attachment in version.attachments where pool.indices.contains(attachment.ref) {
                    contents["\(entry.id)|\(version.lastModificationTime?.timeIntervalSince1970 ?? 0)|\(attachment.name)"] = pool[attachment.ref].dropFirst()
                }
            }
        }
        return contents
    }
}
