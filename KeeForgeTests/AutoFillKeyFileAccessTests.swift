#if os(macOS)
import XCTest
@testable import KeeForge

final class AutoFillKeyFileAccessTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        DatabaseListStore.clearAll()
        AppGroupContainer.defaults.removeObject(forKey: AutoFillKeyFileAccess.defaultsKey)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        DatabaseListStore.clearAll()
        AppGroupContainer.defaults.removeObject(forKey: AutoFillKeyFileAccess.defaultsKey)
        try? FileManager.default.removeItem(at: directory)
    }

    func testRefreshHandsOverAccessOnlyForAutoFillDatabasesWithAKeyFile() throws {
        let shared = try seed("shared")
        let disabled = try seed("disabled", autoFillEnabled: false)
        let withoutKeyFile = try seed("plain", hasKeyFile: false)

        AutoFillKeyFileAccess.refresh(makeBookmark: plainBookmark)

        let url = try XCTUnwrap(AutoFillKeyFileAccess.resolveURL(for: shared))
        XCTAssertEqual(try Data(contentsOf: url), Data("shared".utf8))
        XCTAssertNil(AutoFillKeyFileAccess.resolveURL(for: disabled))
        XCTAssertNil(AutoFillKeyFileAccess.resolveURL(for: withoutKeyFile))
    }

    func testAccessForAnEarlierKeyFileIsNotUsedForANewOne() throws {
        var reference = try seed("old")
        AutoFillKeyFileAccess.refresh(makeBookmark: plainBookmark)

        reference.keyFileBookmarkData = try seed("new").keyFileBookmarkData

        XCTAssertNil(AutoFillKeyFileAccess.resolveURL(for: reference))
    }

    func testAKeyFileOutOfReachDropsEarlierAccess() throws {
        let reference = try seed("key")
        AutoFillKeyFileAccess.refresh(makeBookmark: plainBookmark)

        AutoFillKeyFileAccess.refresh(makeBookmark: { _ in nil })

        XCTAssertNil(AutoFillKeyFileAccess.resolveURL(for: reference))
        XCTAssertNil(AppGroupContainer.defaults.data(forKey: AutoFillKeyFileAccess.defaultsKey))
    }

    func testRemovingADatabaseRemovesItsAccess() throws {
        let removed = try seed("removed")
        let kept = try seed("kept")
        AutoFillKeyFileAccess.refresh(makeBookmark: plainBookmark)

        XCTAssertTrue(DatabaseListStore.remove(id: removed.id))

        XCTAssertNil(AutoFillKeyFileAccess.resolveURL(for: removed))
        XCTAssertNotNil(AutoFillKeyFileAccess.resolveURL(for: kept))
    }

    func testADatabaseRemovedDuringTheRefreshKeepsNoAccess() throws {
        let removed = try seed("removed")

        AutoFillKeyFileAccess.refresh { source in
            XCTAssertTrue(DatabaseListStore.remove(id: removed.id))
            return self.plainBookmark(source)
        }

        XCTAssertNil(AppGroupContainer.defaults.data(forKey: AutoFillKeyFileAccess.defaultsKey))
    }

    func testTurningAutoFillOffRemovesItsAccess() throws {
        let reference = try seed("key")
        AutoFillKeyFileAccess.refresh(makeBookmark: plainBookmark)
        XCTAssertNotNil(AutoFillKeyFileAccess.resolveURL(for: reference))

        XCTAssertEqual(DatabaseListStore.setAutoFillEnabled(false, for: reference), .saved)

        XCTAssertNil(AppGroupContainer.defaults.data(forKey: AutoFillKeyFileAccess.defaultsKey))
    }

    @MainActor
    func testClearingTheKeyFileRemovesItsAccess() async throws {
        let reference = try seed("key")
        AutoFillKeyFileAccess.refresh(makeBookmark: plainBookmark)
        XCTAssertNotNil(AutoFillKeyFileAccess.resolveURL(for: reference))

        try await DatabaseListViewModel().setKeyFile(url: nil, for: reference)

        XCTAssertNil(AppGroupContainer.defaults.data(forKey: AutoFillKeyFileAccess.defaultsKey))
    }

    /// The test host can write to its own temporary folder, as the app can to
    /// a file the user just picked.
    func testAFileThisProcessCanWriteToIsNeverHandedOver() throws {
        let reference = try seed("key")

        XCTAssertNil(AutoFillKeyFileAccess.makeReadOnlyBookmark(from: try XCTUnwrap(reference.keyFileBookmarkData)))
    }

    func testAReadOnlyFileModeIsNotTakenForTheSandbox() throws {
        let file = directory.appendingPathComponent("mode.key")
        try Data("key".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)

        XCTAssertFalse(AutoFillKeyFileAccess.isWriteDeniedBySandbox(file))
    }

    private func plainBookmark(_ source: Data) -> Data? {
        guard let url = SecurityScopedBookmarkManager.resolveURL(from: source)?.url else { return nil }
        return try? url.bookmarkData()
    }

    private func seed(_ name: String, autoFillEnabled: Bool = true, hasKeyFile: Bool = true) throws -> DatabaseReference {
        let database = directory.appendingPathComponent("\(name).kdbx")
        try Data("database".utf8).write(to: database)
        var reference = try TestDatabaseSupport.makeReference(for: database)
        reference.autoFillEnabled = autoFillEnabled
        if hasKeyFile {
            let keyFile = directory.appendingPathComponent("\(name).key")
            try Data(name.utf8).write(to: keyFile)
            reference.keyFileBookmarkData = try SecurityScopedBookmarkManager.makeBookmarkData(for: keyFile, readOnly: true)
            reference.keyFileFilename = keyFile.lastPathComponent
        }
        DatabaseListStore.testUpsert(reference)
        return reference
    }
}
#endif
