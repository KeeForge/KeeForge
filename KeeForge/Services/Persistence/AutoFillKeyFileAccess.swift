#if os(macOS)
import CryptoKit
import Darwin
import Foundation

/// Read-only key-file access the app hands to the Mac AutoFill extension.
///
/// The bookmark in the database list is bound to the app, so the extension
/// cannot use it. A plain bookmark carries access any process that has it can
/// use, until the Mac restarts, so it is kept only in the Keychain group of the
/// app and AutoFill, never in the App Group. It also carries exactly the access
/// its creator holds: made in a session where the user picked the file, it would
/// be writable. The app therefore makes them only at launch, from a read-only
/// bookmark.
enum AutoFillKeyFileAccess {
    private struct Grant: Codable {
        /// SHA-256 of the list's key-file bookmark this was made from.
        let source: Data
        let bookmark: Data
    }

    private static let lock = NSLock()
    #if DEBUG
    /// Stands in for the Keychain item in a unit-test host, which must not replace the developer's own.
    nonisolated(unsafe) static var itemForTesting: Data?
    #endif

    /// Replaces every stored grant. Call once, at launch.
    static func refresh(makeBookmark: (Data) -> Data? = makeReadOnlyBookmark) {
        var grants: [String: Grant] = [:]
        for reference in DatabaseListStore.databases where reference.autoFillEnabled {
            guard let source = reference.keyFileBookmarkData, let bookmark = makeBookmark(source) else { continue }
            grants[reference.id.uuidString] = Grant(source: digest(source), bookmark: bookmark)
        }
        lock.withLock { store(grants) }
        // The list can change while the bookmarks are made.
        removeOutdated()
    }

    /// Drops access the list no longer calls for. Call after a list change that ends it.
    static func removeOutdated() {
        lock.withLock {
            // An item that cannot be read cannot be checked, so it goes too.
            guard let grants = load() else { return store([:]) }
            let references = DatabaseListStore.databases.filter(\.autoFillEnabled)
            let current = grants.filter { id, grant in
                references.contains { $0.id.uuidString == id && $0.keyFileBookmarkData.map(digest) == grant.source }
            }
            if current.count != grants.count { store(current) }
        }
    }

    /// The key file, if access was handed over for the one the list names now.
    static func resolveURL(for reference: DatabaseReference) -> URL? {
        guard let source = reference.keyFileBookmarkData,
              let grant = lock.withLock({ load() })?[reference.id.uuidString], grant.source == digest(source) else { return nil }
        var isStale = false
        return try? URL(resolvingBookmarkData: grant.bookmark, options: [.withoutUI, .withoutMounting],
                        relativeTo: nil, bookmarkDataIsStale: &isStale)
    }

    /// Nil when the file is out of reach or this process could write to it.
    static func makeReadOnlyBookmark(from source: Data) -> Data? {
        // Bookmarks stored by older versions can be writable.
        guard let original = resolveScoped(source),
              let readOnly = try? SecurityScopedBookmarkManager.makeBookmarkData(for: original, readOnly: true),
              let url = resolveScoped(readOnly), url.startAccessingSecurityScopedResource() else { return nil }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil),
              isWriteDeniedBySandbox(url) else { return nil }
        return bookmark
    }

    /// The sandbox answers EPERM; EACCES is only the file's own mode, which its owner could change.
    static func isWriteDeniedBySandbox(_ url: URL) -> Bool {
        access(url.path, W_OK) != 0 && errno == EPERM
    }

    private static func resolveScoped(_ data: Data) -> URL? {
        var isStale = false
        return try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                        relativeTo: nil, bookmarkDataIsStale: &isStale)
    }

    private static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private static func load() -> [String: Grant]? {
        readItem().flatMap { try? PropertyListDecoder().decode([String: Grant].self, from: $0) }
    }

    private static func store(_ grants: [String: Grant]) {
        replaceItem(grants.isEmpty ? nil : try? PropertyListEncoder().encode(grants))
    }

    private static func readItem() -> Data? {
        #if DEBUG
        if AppGroupContainer.isRedirectedForTesting { return itemForTesting }
        #endif
        return KeychainService.autoFillKeyFileAccess()
    }

    /// Without the item AutoFill reports the key file as unreadable; there is no less protected place to fall back to.
    private static func replaceItem(_ data: Data?) {
        #if DEBUG
        if AppGroupContainer.isRedirectedForTesting {
            itemForTesting = data
            return
        }
        #endif
        try? KeychainService.replaceAutoFillKeyFileAccess(data)
    }
}
#endif
