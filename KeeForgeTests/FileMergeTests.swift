import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// Merge from File through the screen's model and a real session: picked file, key, review, save.
@MainActor
final class FileMergeTests: XCTestCase {
    private let password = KDBXTestFixture.kitchenSink.password
    private var directory: URL!
    private var bundle: Bundle { Bundle(for: Self.self) }

    override func setUp() async throws {
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        DatabaseListStore.clearAll()
        PendingLocalSaveStore.clearAll()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        DatabaseListStore.clearAll()
        PendingLocalSaveStore.clearAll()
    }

    // MARK: - Merging

    func testReviewsThenSavesBothCopiesWithEveryAttachment() async throws {
        let setup = try await open()
        let before = try Data(contentsOf: setup.url)
        let original = try parse(before)
        let other = try writeOther(divergedCopy())
        let otherBytes = try Data(contentsOf: other)
        let expected = try attachments(in: before).merging(attachments(in: otherBytes)) { mine, _ in mine }

        await setup.model.loadFile(at: other)
        XCTAssertNil(setup.model.errorMessage)
        XCTAssertFalse(setup.model.needsKey, "The open database's own key is tried first")
        let changes = try XCTUnwrap(setup.model.changes)
        XCTAssertEqual(changes.added.map(\.title), ["Only in the other copy"])
        XCTAssertEqual(changes.updated.map(\.title), ["Changed in the other copy"])
        XCTAssertEqual(changes.removed.count, 1)
        XCTAssertEqual(try Data(contentsOf: setup.url), before, "Reviewing writes nothing")
        XCTAssertTrue(DatabaseListStore.recentBackups(for: setup.session.databaseReference).isEmpty)
        XCTAssertFalse(setup.session.isDirty)

        await setup.model.merge()
        XCTAssertEqual(setup.model.outcome, .saved)
        XCTAssertNil(setup.model.changes)
        XCTAssertFalse(setup.session.isDirty)

        let after = try Data(contentsOf: setup.url)
        let reopened = try parse(after)
        let titles = reopened.rootGroup.allEntries.map(\.title)
        XCTAssertTrue(titles.contains("Only in the other copy"))
        XCTAssertFalse(titles.contains(changes.removed[0].title))
        XCTAssertEqual(reopened.rootGroup.allEntries.count, original.rootGroup.allEntries.count)
        let saved = try attachments(in: after)
        for (key, content) in expected where !key.hasPrefix(changes.removed[0].id.uuidString) {
            XCTAssertEqual(saved[key], content, "Lost or changed: \(key)")
        }
        XCTAssertEqual(reopened.header.cipherID, original.header.cipherID)
        XCTAssertEqual(try Data(contentsOf: other), otherBytes, "The other copy is only read")
        let backup = try XCTUnwrap(DatabaseListStore.recentBackups(for: setup.session.databaseReference).first)
        XCTAssertEqual(try Data(contentsOf: backup), before)

        // The session holds the saved state: it opens the new attachment, and another edit saves over it.
        let added = try XCTUnwrap(setup.session.currentRootGroup?.allEntries.first { $0.title == "Only in the other copy" })
        XCTAssertEqual(setup.session.binaryPool?[added.attachments[0].ref]?.data, Data("new file".utf8))
        try setup.session.applyEntryEdit(.createEntry(parentGroupID: try XCTUnwrap(setup.session.workspaceRootGroupID),
                                                      draft: EntryDraftPayload(title: "Afterwards", password: "synthetic")))
        try await setup.session.save()
        let last = try Data(contentsOf: setup.url)
        XCTAssertTrue(try parse(last).rootGroup.allEntries.contains { $0.title == "Afterwards" })
        for (key, content) in saved { XCTAssertEqual(try attachments(in: last)[key], content) }
    }

    func testMergingTheSameCopyAgainFindsNothing() async throws {
        let setup = try await open()
        let other = try writeOther(divergedCopy())
        await setup.model.loadFile(at: other)
        await setup.model.merge()
        let saved = try Data(contentsOf: setup.url)
        await setup.model.loadFile(at: other)
        XCTAssertEqual(setup.model.changes?.isEmpty, true)
        XCTAssertFalse(setup.model.canMerge)
        await setup.model.merge()
        XCTAssertEqual(try Data(contentsOf: setup.url), saved)
    }

    // MARK: - The other copy's key

    func testAsksForTheKeyOnlyWhenTheDatabasesOwnFailsAndKeepsTheDatabasesKey() async throws {
        let setup = try await open()
        let keyFile = directory.appendingPathComponent("other.key")
        try Data(repeating: 0x42, count: 32).write(to: keyFile)
        let other = try writeOther(divergedCopy(password: "other password", keyFileData: Data(contentsOf: keyFile)))

        await setup.model.loadFile(at: other)
        XCTAssertTrue(setup.model.needsKey)
        XCTAssertNil(setup.model.errorMessage, "The first attempt is not the user's mistake")
        XCTAssertFalse(setup.model.canUseKey)

        setup.model.password = "other password"
        await setup.model.openWithKey()
        XCTAssertTrue(setup.model.needsKey)
        XCTAssertNotNil(setup.model.errorMessage)
        XCTAssertNotNil(setup.model.fileName, "The file stays picked for another try")

        await setup.model.selectKeyFile(at: keyFile)
        XCTAssertEqual(setup.model.keyFileName, "other.key")
        XCTAssertNil(setup.model.errorMessage)
        await setup.model.openWithKey()
        XCTAssertFalse(setup.model.needsKey)
        XCTAssertEqual(setup.model.password, "", "The key is dropped as soon as it has been used")
        XCTAssertNil(setup.model.keyFileName)

        await setup.model.merge()
        XCTAssertEqual(setup.model.outcome, .saved)
        XCTAssertTrue(try parse(Data(contentsOf: setup.url)).rootGroup.allEntries.contains { $0.title == "Only in the other copy" })
        XCTAssertNil(setup.session.databaseReference.keyFileFilename)
    }

    func testAnUnusableKeyFileKeepsTheFilePicked() async throws {
        let setup = try await open()
        let empty = directory.appendingPathComponent("empty.key")
        try Data().write(to: empty)
        await setup.model.loadFile(at: try writeOther(divergedCopy(password: "other password")))
        await setup.model.selectKeyFile(at: directory.appendingPathComponent("missing.key"))
        XCTAssertNotNil(setup.model.errorMessage)
        XCTAssertNil(setup.model.keyFileName)
        await setup.model.selectKeyFile(at: empty)
        await setup.model.openWithKey()
        XCTAssertEqual(setup.model.errorMessage, String(localized: "The key file could not be read."))
        XCTAssertTrue(setup.model.needsKey)
        setup.model.clearKeyFile()
        setup.model.password = "other password"
        await setup.model.openWithKey()
        XCTAssertNotNil(setup.model.changes)
    }

    func testThePickedKeyFilesBytesAreWipedOnceItIsHeld() async throws {
        let setup = try await open()
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: 32, alignment: 1)
        defer { bytes.deallocate() }
        bytes.copyBytes(from: [UInt8](repeating: 0x42, count: 32))
        let address = UInt(bitPattern: bytes.baseAddress)
        let other = try divergedCopy(password: "other password", keyFileData: Data(repeating: 0x42, count: 32))
        let model = FileMergeViewModel(session: setup.session, readFile: { url, _ in
            guard url.pathExtension == "key", let pointer = UnsafeMutableRawPointer(bitPattern: address) else { return other }
            return Data(bytesNoCopy: pointer, count: 32, deallocator: .none)
        })
        await model.loadFile(at: URL(fileURLWithPath: "/other.kdbx"))
        await model.selectKeyFile(at: URL(fileURLWithPath: "/other.key"))
        XCTAssertEqual(model.keyFileName, "other.key")
        XCTAssertTrue(bytes.allSatisfy { $0 == 0 })

        model.password = "other password"
        await model.openWithKey()
        XCTAssertNotNil(model.changes, "The held copy still opens the file")
        XCTAssertNil(model.keyFileName)
    }

    func testAHardwareKeyFileIsRefusedWithAnExplanation() async throws {
        let setup = try await open()
        let fixture = KDBXTestFixture.challengeResponse
        await setup.model.loadFile(at: try writeOther(fixture.data(in: bundle)))
        XCTAssertTrue(setup.model.needsKey)
        setup.model.password = fixture.password
        await setup.model.openWithKey()
        XCTAssertNil(setup.model.changes)
        XCTAssertTrue(try XCTUnwrap(setup.model.errorMessage).contains("YubiKey"))
    }

    // MARK: - Files that are refused

    func testRefusesFilesThatCannotBeMerged() async throws {
        let setup = try await open()
        let before = try Data(contentsOf: setup.url)
        let damaged = try Data(before.prefix(before.count / 2))
        let other = KDBXTestFixture.test
        let root = try other.parse(in: bundle, sessionKey: SymmetricKey(size: .bits256)).rootGroup.groups.first
        XCTAssertEqual(root?.id, setup.session.currentRootGroup?.groups.first?.id, "Precondition: the same root UUID and the same key")
        let cases: [(String, Data, Error)] = [
            ("another database", try other.data(in: bundle), DatabaseFileMerge.Failure.differentDatabase),
            ("KDBX 3.1", try KDBXTestFixture.legacyKDBX31.data(in: bundle), FileMergeFailure.legacyFormat),
            ("not a database", Data("not a database".utf8), FileMergeFailure.unreadable),
            ("empty", Data(), FileMergeFailure.unreadable),
            ("damaged", damaged, FileMergeFailure.unreadable),
        ]
        for (name, data, expected) in cases {
            do {
                _ = try await setup.session.prepareFileMerge(data: data, key: nil)
                XCTFail("Accepted \(name)")
            } catch {
                XCTAssertEqual(error as NSError, expected as NSError, name)
            }
            await setup.model.loadFile(at: try writeOther(data))
            XCTAssertNotNil(setup.model.errorMessage, name)
            XCTAssertNil(setup.model.changes, name)
            XCTAssertNil(setup.model.fileName, name)
        }
        await setup.model.loadFile(at: directory.appendingPathComponent("missing.kdbx"))
        XCTAssertNotNil(setup.model.errorMessage)
        XCTAssertEqual(try Data(contentsOf: setup.url), before)
    }

    func testAnOversizedFileIsRefusedBeforeItIsRead() async throws {
        let url = directory.appendingPathComponent("large.kdbx")
        try Data(count: 11).write(to: url)
        do {
            _ = try await FileMergeViewModel.readInPlace(url, maximumByteCount: 10)
            XCTFail("Read a file over the limit")
        } catch CocoaError.fileReadTooLarge {}

        let setup = try await open()
        let model = FileMergeViewModel(session: setup.session, readFile: { _, _ in throw CocoaError(.fileReadTooLarge) })
        await model.loadFile(at: url)
        XCTAssertEqual(model.errorMessage, String(localized: "This file is too large for KeeForge to merge."))
        XCTAssertNil(model.fileName)
    }

    // MARK: - Session state

    func testUnsavedChangesAndEditsDuringTheReviewBlockTheMerge() async throws {
        let setup = try await open()
        let other = try writeOther(divergedCopy())
        await setup.model.loadFile(at: other)
        XCTAssertTrue(setup.model.canMerge)
        try setup.session.applyEntryEdit(.createEntry(parentGroupID: try XCTUnwrap(setup.session.workspaceRootGroupID),
                                                      draft: EntryDraftPayload(title: "Unsaved", password: "synthetic")))
        let before = try Data(contentsOf: setup.url)
        await setup.model.merge()
        XCTAssertNotNil(setup.model.errorMessage)
        XCTAssertNil(setup.model.outcome)
        XCTAssertEqual(try Data(contentsOf: setup.url), before)
        XCTAssertTrue(setup.session.isDirty, "The edit is still there to save")
        XCTAssertFalse(setup.session.isReadyForFileMerge)
        await setup.model.loadFile(at: other)
        XCTAssertEqual(setup.model.errorMessage, FileMergeViewModel.unfinishedChangesMessage)
    }

    func testLockingDropsTheReviewAndItsResult() async throws {
        let setup = try await open()
        let other = try writeOther(divergedCopy())
        let before = try Data(contentsOf: setup.url)
        let proposal = try await setup.session.prepareFileMerge(data: Data(contentsOf: other), key: nil)
        setup.session.lockRequest(force: true)
        await assertThrows(FileMergeFailure.sessionUnavailable) { _ = try await setup.session.saveFileMerge(proposal) }
        await assertThrows(FileMergeFailure.sessionUnavailable) {
            _ = try await setup.session.prepareFileMerge(data: try Data(contentsOf: other), key: nil)
        }
        await setup.session.unlock(password: password)
        XCTAssertEqual(setup.session.state, .unlocked)
        await assertThrows(FileMergeFailure.sessionUnavailable) { _ = try await setup.session.saveFileMerge(proposal) }
        XCTAssertEqual(try Data(contentsOf: setup.url), before)
    }

    func testClosingTheScreenWhileTheFileIsReadDiscardsIt() async throws {
        let setup = try await open()
        let bytes = try divergedCopy()
        let gate = AsyncStream<Void>.makeStream()
        let model = FileMergeViewModel(session: setup.session, readFile: { _, _ in
            for await _ in gate.stream { break }
            return bytes
        })
        let load = Task { await model.loadFile(at: URL(fileURLWithPath: "/picked.kdbx")) }
        while model.activity != .reading { await Task.yield() }
        model.discard()
        gate.continuation.yield()
        await load.value
        XCTAssertNil(model.changes)
        XCTAssertNil(model.fileName)
        XCTAssertNil(model.activity)
    }

    // MARK: - Saving

    func testAFailedSaveLeavesTheDatabaseAsItWasAndCanBeRetried() async throws {
        let attempts = Attempts()
        let setup = try await open(save: { draft, reference, key, hash, reconciled, newKey, settings in
            if await attempts.next() == 1 { throw CocoaError(.fileWriteOutOfSpace) }
            return try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key, openTimeSHA512: hash,
                                                     reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp, newCompositeKey: newKey,
                                                     encryptionSettings: settings)
        })
        let before = try Data(contentsOf: setup.url)
        let titles = setup.session.currentRootGroup?.allEntries.map(\.title)
        await setup.model.loadFile(at: try writeOther(divergedCopy()))
        await setup.model.merge()
        XCTAssertNotNil(setup.model.errorMessage)
        XCTAssertNil(setup.model.outcome)
        XCTAssertEqual(try Data(contentsOf: setup.url), before)
        XCTAssertEqual(setup.session.currentRootGroup?.allEntries.map(\.title), titles)
        XCTAssertFalse(setup.session.isDirty)
        XCTAssertFalse(setup.session.isSaving)

        XCTAssertTrue(setup.model.canMerge)
        await setup.model.merge()
        XCTAssertEqual(setup.model.outcome, .saved)
        XCTAssertNotEqual(try Data(contentsOf: setup.url), before)
    }

    func testAFileThatChangedOnDiskIsNotOverwritten() async throws {
        let setup = try await open()
        await setup.model.loadFile(at: try writeOther(divergedCopy()))
        let newer = try divergedCopy()
        try newer.write(to: setup.url)
        await setup.model.merge()
        XCTAssertNil(setup.model.outcome)
        XCTAssertNotNil(setup.model.errorMessage)
        XCTAssertNil(setup.session.saveConflict, "Nothing is staged, so there is no conflict to resolve")
        XCTAssertFalse(setup.session.isDirty)
        XCTAssertEqual(try Data(contentsOf: setup.url), newer)
    }

    func testAnUnconfirmedSaveEndsTheMergeWithItsWarning() async throws {
        let hash = Data("unconfirmed".utf8)
        for (result, isCommitted) in [(SaveResult.committedWithoutConfirmedDurability(newSHA512: hash), true),
                                      (.indeterminate(scope: .databaseFile), false)] {
            let setup = try await open(save: { _, _, _, _, _, _, _ in result })
            await setup.model.loadFile(at: try writeOther(divergedCopy()))
            await setup.model.merge()
            let expected: FileMergeOutcome = isCommitted
                ? .savedWithWarning(message: SaveDurabilityWarning().localizedDescription)
                : .unconfirmed(message: SaveUnknownOutcomeWarning(scope: .databaseFile).localizedDescription)
            XCTAssertEqual(setup.model.outcome, expected, "Only a save that took effect may be called merged")
            XCTAssertFalse(setup.model.canMerge, "A save that may have taken effect is not offered again")
            let titles = setup.session.currentRootGroup?.allEntries.map(\.title) ?? []
            XCTAssertEqual(titles.contains("Only in the other copy"), isCommitted)
        }
    }

    func testLockingDuringTheSaveAdoptsNothing() async throws {
        let box = SessionBox()
        let setup = try await open(save: { _, _, _, _, _, _, _ in
            await box.lock()
            return .saved(newSHA512: Data("saved".utf8))
        })
        box.session = setup.session
        let proposal = try await setup.session.prepareFileMerge(data: try divergedCopy(), key: nil)
        do {
            _ = try await setup.session.saveFileMerge(proposal)
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(setup.session.state, .locked)
        XCTAssertNil(setup.session.currentRootGroup)
        XCTAssertFalse(setup.session.isSaving)
    }

    // MARK: - Helpers

    private actor Attempts {
        private var count = 0
        func next() -> Int { count += 1; return count }
    }

    @MainActor private final class SessionBox {
        weak var session: DatabaseViewModel?
        func lock() { session?.lockRequest(force: true) }
    }

    private func assertThrows(_ expected: FileMergeFailure, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? FileMergeFailure, expected, line: line)
        }
    }

    private func open(save: DatabaseViewModel.LocalSaveOperation? = nil) async throws
        -> (session: DatabaseViewModel, model: FileMergeViewModel, url: URL) {
        let url = directory.appendingPathComponent(UUID().uuidString + ".kdbx")
        try KDBXTestFixture.kitchenSink.data(in: bundle).write(to: url)
        let reference = try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: false)
        DatabaseListStore.testUpsert(reference)
        let session = DatabaseViewModel(
            databaseReference: reference,
            localSaveOperation: save ?? { draft, reference, key, hash, reconciled, newKey, settings in
                try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key, openTimeSHA512: hash,
                                                  reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp, newCompositeKey: newKey,
                                                  encryptionSettings: settings)
            },
            quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false })
        await session.unlock(password: password)
        XCTAssertEqual(session.state, .unlocked)
        return (session, FileMergeViewModel(session: session), url)
    }

    private func writeOther(_ data: Data) throws -> URL {
        let url = directory.appendingPathComponent("other-\(UUID().uuidString).kdbx")
        try data.write(to: url)
        return url
    }

    /// The fixture as another device left it: the attachment pool is stored in reverse, one entry is new and brings a
    /// file, one is changed and one was deleted permanently.
    private func divergedCopy(password: String? = nil, keyFileData: Data? = nil) throws -> Data {
        let key = SymmetricKey(size: .bits256)
        let fixture = try KDBXTestFixture.kitchenSink.parse(in: bundle, sessionKey: key)
        var meta = fixture.meta, header = fixture.header
        let count = header.innerHeaderBinaryFields.count
        XCTAssertGreaterThan(count, 1, "Precondition: reversing the pool renumbers it")
        header.innerHeaderBinaryFields = header.innerHeaderBinaryFields.reversed() + [Data([1]) + Data("new file".utf8)]
        func renumber(_ entry: inout KPEntry) {
            for index in entry.attachments.indices { entry.attachments[index].ref = count - 1 - entry.attachments[index].ref }
            for index in entry.history.indices { renumber(&entry.history[index]) }
        }
        func visit(_ group: KPGroup) {
            for index in group.entries.indices { renumber(&group.entries[index]) }
            group.groups.forEach(visit)
        }
        visit(fixture.rootGroup)
        let now = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        let group = try XCTUnwrap(fixture.rootGroup.groups.first?.groups.first { $0.name == "Attachments" })
        let removed = try XCTUnwrap(group.entries.firstIndex { $0.title == "Dedup Entry B" })
        meta.deletedObjects.append(KPDeletedObject(uuid: group.entries.remove(at: removed).id, deletionTime: now))
        let changed = try XCTUnwrap(group.entries.firstIndex { $0.title == "Multi Attachment Entry" })
        group.entries[changed].title = "Changed in the other copy"
        group.entries[changed].lastModificationTime = now
        var added = KPEntry(title: "Only in the other copy", creationTime: now, lastModificationTime: now)
        added.attachments = [KPAttachment(name: "new.txt", ref: count, insertionIndex: 0)]
        group.entries.append(added)
        return try KDBXWriter.write(rootGroup: fixture.rootGroup, meta: meta,
                                    compositeKey: KDBXCrypto.compositeKey(password: password ?? self.password, keyFileData: keyFileData),
                                    header: header, sessionKey: key, kdfPolicy: .mainApp)
    }

    private func parse(_ data: Data) throws -> KDBXParser.Opened {
        try KDBXParser.parse(data: data, compositeKey: KDBXCrypto.compositeKey(password: password, keyFileData: nil),
                             sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .mainApp)
    }

    /// Every version's attachments by entry, version time and name.
    private func attachments(in data: Data) throws -> [String: Data] {
        let opened = try parse(data)
        var contents: [String: Data] = [:]
        for entry in opened.rootGroup.allEntries {
            for version in [entry] + entry.history {
                for attachment in version.attachments {
                    contents["\(entry.id)|\(version.lastModificationTime?.timeIntervalSince1970 ?? 0)|\(attachment.name)"] =
                        opened.header.innerHeaderBinaryFields[attachment.ref].dropFirst()
                }
            }
        }
        return contents
    }
}
