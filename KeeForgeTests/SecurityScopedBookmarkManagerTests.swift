import XCTest
@testable import KeeForge

/// Covers the macOS-port load-bearing change: on macOS, bookmarks must be
/// created AND resolved with `.withSecurityScope` or file access silently
/// fails after relaunch under the sandbox. iOS behavior is unchanged
/// (implicit security scope, `options: []` in both directions).
final class SecurityScopedBookmarkManagerTests: XCTestCase {
    func testBookmarkRoundTripResolvesAndGrantsAccess() throws {
        let url = try makeTemporaryFileURL(name: "bookmark-roundtrip.kdbx")

        let bookmarkData = try SecurityScopedBookmarkManager.makeBookmarkData(for: url)
        let resolved = try XCTUnwrap(SecurityScopedBookmarkManager.resolveURL(from: bookmarkData))

        XCTAssertEqualFilePaths(resolved.url, url)
        XCTAssertFalse(resolved.isStale)

        // On macOS this exercises the `.withSecurityScope` resolution path;
        // start/stop must succeed and the file must be readable through it.
        let accessed = resolved.url.startAccessingSecurityScopedResource()
        defer {
            if accessed { resolved.url.stopAccessingSecurityScopedResource() }
        }
        XCTAssertEqual(try Data(contentsOf: resolved.url), Data("fixture".utf8))
        try Data("updated".utf8).write(to: resolved.url)
        XCTAssertEqual(try Data(contentsOf: url), Data("updated".utf8))
    }

    func testReadOnlyBookmarkRoundTripResolvesAndReadsFile() throws {
        let url = try makeTemporaryFileURL(name: "read-only-scope.keyx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let bookmark = try SecurityScopedBookmarkManager.makeBookmarkData(for: url, readOnly: true)
        let resolved = try XCTUnwrap(SecurityScopedBookmarkManager.resolveURL(from: bookmark))
        XCTAssertEqualFilePaths(resolved.url, url)
        XCTAssertFalse(resolved.isStale)
        let accessed = resolved.url.startAccessingSecurityScopedResource()
        defer {
            if accessed { resolved.url.stopAccessingSecurityScopedResource() }
        }
        XCTAssertEqual(try Data(contentsOf: resolved.url), Data("fixture".utf8))
    }

    #if os(macOS)
    func testMacLockedKeyFileBookmarkRoundTrip() throws {
        let url = try makeTemporaryFileURL(name: "locked.keyx")
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isUserImmutableKey]).isUserImmutable, true)
        XCTAssertEqual(try Data(contentsOf: url), Data("fixture".utf8))

        let bookmark = try SecurityScopedBookmarkManager.makeBookmarkData(for: url, readOnly: true)
        let resolved = try XCTUnwrap(SecurityScopedBookmarkManager.resolveURL(from: bookmark))
        let accessed = resolved.url.startAccessingSecurityScopedResource()
        defer {
            if accessed { resolved.url.stopAccessingSecurityScopedResource() }
        }
        XCTAssertEqual(try Data(contentsOf: resolved.url), Data("fixture".utf8))
    }

    func testMacReadOnlyKeyFileBookmarkRoundTrip() throws {
        let url = try makeTemporaryFileURL(name: "readonly.keyx")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), Data("fixture".utf8))

        let bookmark = try SecurityScopedBookmarkManager.makeBookmarkData(for: url, readOnly: true)
        let resolved = try XCTUnwrap(SecurityScopedBookmarkManager.resolveURL(from: bookmark))
        let accessed = resolved.url.startAccessingSecurityScopedResource()
        defer {
            if accessed { resolved.url.stopAccessingSecurityScopedResource() }
        }
        XCTAssertEqual(try Data(contentsOf: resolved.url), Data("fixture".utf8))
    }

    func testMacBookmarkIsCreatedWithSecurityScope() throws {
        let url = try makeTemporaryFileURL(name: "scoped-creation.kdbx")

        let bookmarkData = try SecurityScopedBookmarkManager.makeBookmarkData(for: url)

        // Resolving with `.withSecurityScope` throws for bookmarks that were
        // not created with security scope, so a successful scoped resolution
        // proves the manager created a security-scoped bookmark on macOS.
        var isStale = false
        let resolved = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        XCTAssertEqualFilePaths(resolved, url)

        let accessed = resolved.startAccessingSecurityScopedResource()
        defer {
            if accessed { resolved.stopAccessingSecurityScopedResource() }
        }
        XCTAssertEqual(try Data(contentsOf: resolved), Data("fixture".utf8))
    }
    #endif

    func testResolutionSupportsPlainBookmarks() throws {
        // Older (plain) bookmark data must still resolve on both platforms
        // (including via the macOS fallback) instead of returning nil.
        let url = try makeTemporaryFileURL(name: "plain-fallback.kdbx")
        let plainBookmarkData = try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        let resolved = try XCTUnwrap(SecurityScopedBookmarkManager.resolveURL(from: plainBookmarkData))
        XCTAssertEqualFilePaths(resolved.url, url)
    }

    func testIsInTrashDirectoryMatchesExactTrashPathComponent() throws {
        let trashedURL = try makeTemporaryFileURL(name: ".Trash/trashed.kdbx")

        XCTAssertTrue(SecurityScopedBookmarkManager.isInTrashDirectory(trashedURL))
    }

    func testIsInTrashDirectoryMatchesNestedTrashSubfolder() throws {
        let trashedURL = try makeTemporaryFileURL(name: ".Trash/subfolder/trashed.kdbx")

        XCTAssertTrue(SecurityScopedBookmarkManager.isInTrashDirectory(trashedURL))
    }

    func testIsInTrashDirectoryIgnoresSimilarlyNamedFolders() throws {
        // Only the exact ".Trash" component counts; a user folder that merely
        // starts with the same prefix must stay fully usable.
        let lookalikeURL = try makeTemporaryFileURL(name: ".TrashCan/database.kdbx")

        XCTAssertFalse(SecurityScopedBookmarkManager.isInTrashDirectory(lookalikeURL))
    }

    func testIsInTrashDirectoryIsFalseForRegularFiles() throws {
        let url = try makeTemporaryFileURL(name: "regular.kdbx")

        XCTAssertFalse(SecurityScopedBookmarkManager.isInTrashDirectory(url))
    }

    private func makeTemporaryFileURL(name: String) throws -> URL {
        let rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = rootDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        try Data("fixture".utf8).write(to: url)
        return url
    }
}
