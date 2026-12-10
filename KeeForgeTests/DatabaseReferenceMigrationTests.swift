import XCTest
@testable import KeeForge

final class DatabaseReferenceMigrationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
    }

    override func tearDown() {
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
        super.tearDown()
    }

    func testMigrationFromSharedVaultStoreCreatesSingleReferenceAndCopiesLegacyCache() throws {
        let sourceData = Data("legacy-cache".utf8)
        let url = try makeTemporaryFileURL(name: "legacy.kdbx", contents: sourceData)

        try SharedVaultStore.saveBookmark(for: url)
        try SharedVaultStore.cacheDatabaseCopy(sourceData, sourceURL: url)

        guard case .initialized = DatabaseListStore.initializeRegistry() else { return XCTFail("Expected explicit migration") }
        let migratedReference = try XCTUnwrap(DatabaseListStore.databases.first)
        let migratedCacheURL = try XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: migratedReference.id))

        XCTAssertEqual(DatabaseListStore.databases.count, 1)
        XCTAssertEqual(migratedReference.filename, "legacy.kdbx")
        XCTAssertTrue(migratedReference.isQuickLaunch)
        XCTAssertEqual(migratedReference.legacyKeychainFilename, "legacy.kdbx")
        XCTAssertEqual(migratedReference.bookmarkData, SharedVaultStore.legacyBookmarkData)
        XCTAssertEqual(try Data(contentsOf: migratedCacheURL), sourceData)
    }

    func testMigrationIsIdempotentAcrossRepeatedReads() throws {
        let url = try makeTemporaryFileURL(name: "stable.kdbx")

        try SharedVaultStore.saveBookmark(for: url)

        guard case .initialized = DatabaseListStore.initializeRegistry() else { return XCTFail("Expected explicit migration") }
        guard case .alreadyPresent = DatabaseListStore.initializeRegistry() else { return XCTFail("Expected idempotent initialization") }
        let firstRead = try XCTUnwrap(DatabaseListStore.databases.first)
        let secondRead = try XCTUnwrap(DatabaseListStore.databases.first)

        XCTAssertEqual(DatabaseListStore.databases.count, 1)
        XCTAssertEqual(firstRead.id, secondRead.id)
    }

    func testMigrationFromSharedVaultStoreProducesAutoFillEnabledReference() throws {
        let sourceData = Data("legacy-cache".utf8)
        let url = try makeTemporaryFileURL(name: "legacy.kdbx", contents: sourceData)

        try SharedVaultStore.saveBookmark(for: url)
        try SharedVaultStore.cacheDatabaseCopy(sourceData, sourceURL: url)

        guard case .initialized = DatabaseListStore.initializeRegistry() else { return XCTFail("Expected explicit migration") }
        let migratedReference = try XCTUnwrap(DatabaseListStore.databases.first)
        XCTAssertTrue(migratedReference.autoFillEnabled)

        // Even with the pointer cleared, the gated legacy fallback (which
        // requires `legacyKeychainFilename != nil && autoFillEnabled`) must
        // accept the migrated reference.
        DatabaseListStore.activeAutoFillDatabaseID = nil
        XCTAssertNil(DatabaseListStore.activeAutoFillDatabaseID)
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabase?.id, migratedReference.id)
    }

    func testDecodingLegacyReferenceWithoutSourceDefaultsToLocal() throws {
        let legacy = LegacyDatabaseReferencePayload(
            id: UUID(),
            nickname: "Legacy",
            filename: "legacy.kdbx",
            bookmarkData: Data("bookmark".utf8),
            keyFileBookmarkData: nil,
            keyFileFilename: nil,
            isQuickLaunch: true,
            lastOpenedAt: Date(timeIntervalSince1970: 200),
            addedAt: Date(timeIntervalSince1970: 100),
            colorTag: nil,
            legacyKeychainFilename: "legacy.kdbx"
        )

        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(DatabaseReference.self, from: data)

        XCTAssertFalse(decoded.isCloudBacked)
        XCTAssertNil(decoded.cloudSyncMetadata)
        XCTAssertEqual(decoded.filename, legacy.filename)
        XCTAssertEqual(decoded.legacyKeychainFilename, legacy.legacyKeychainFilename)
    }

    private struct LegacyDatabaseReferencePayload: Codable {
        let id: UUID
        let nickname: String?
        let filename: String
        let bookmarkData: Data?
        let keyFileBookmarkData: Data?
        let keyFileFilename: String?
        let isQuickLaunch: Bool
        let lastOpenedAt: Date?
        let addedAt: Date
        let colorTag: String?
        let legacyKeychainFilename: String?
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
