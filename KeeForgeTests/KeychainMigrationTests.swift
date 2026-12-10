import XCTest
@testable import KeeForge

final class KeychainMigrationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DatabaseListStore.clearAll()
        SharedVaultStore.clearBookmark()
    }

    override func tearDown() {
        DatabaseListStore.clearAll()
        SharedVaultStore.clearBookmark()
        super.tearDown()
    }

    func testClearLegacyKeychainFilenamePreservesDatabaseIdentity() throws {
        let url = try makeTemporaryFileURL(name: "clear-legacy.kdbx")
        try SharedVaultStore.saveBookmark(for: url)
        guard case .initialized = DatabaseListStore.initializeRegistry() else { return XCTFail("Expected migration") }

        let migratedReference = try XCTUnwrap(DatabaseListStore.databases.first)
        DatabaseListStore.clearLegacyKeychainFilename(for: migratedReference)

        let updatedReference = try XCTUnwrap(DatabaseListStore.databases.first)
        XCTAssertEqual(updatedReference.id, migratedReference.id)
        XCTAssertNil(updatedReference.legacyKeychainFilename)
    }

    func testUnconfirmedLegacyCleanupDoesNotReportSuccess() throws {
        let url = try makeTemporaryFileURL(name: "legacy-uncertain.kdbx")
        try SharedVaultStore.saveBookmark(for: url)
        guard case .initialized = DatabaseListStore.initializeRegistry() else { return XCTFail("Expected migration") }
        let reference = try XCTUnwrap(DatabaseListStore.databases.first)
        var io = DurableFileWriteIO()
        io.afterPublication = { _ in throw POSIXError(.EIO) }
        XCTAssertFalse(DatabaseListStore.clearLegacyKeychainFilename(for: reference, io: io))
        XCTAssertNil(DatabaseListStore.databases.first?.legacyKeychainFilename)
    }

    private func makeTemporaryFileURL(name: String, contents: Data = Data("fixture".utf8)) throws -> URL {
        let rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = rootDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        try contents.write(to: url)
        return url
    }
}
