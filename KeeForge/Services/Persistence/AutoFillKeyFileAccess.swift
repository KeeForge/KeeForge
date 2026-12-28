#if os(macOS)
import CryptoKit
import Darwin
import Foundation

/// Read-only key-file access the app hands to the Mac AutoFill extension.
///
/// The bookmark in the database list is bound to the app, so the extension
/// cannot use it. A plain bookmark carries access any process can use, until
/// the Mac restarts, and carries exactly the access its creator holds: made in
/// a session where the user picked the file, it would be writable. The app
/// therefore makes them only at launch, from a read-only bookmark.
enum AutoFillKeyFileAccess {
    private struct Grant: Codable {
        /// SHA-256 of the list's key-file bookmark this was made from.
        let source: Data
        let bookmark: Data
    }

    static let defaultsKey = "KeeForge.autoFillKeyFileAccess"

    /// Replaces every stored grant. Call once, at launch.
    static func refresh(makeBookmark: (Data) -> Data? = makeReadOnlyBookmark) {
        var grants: [String: Grant] = [:]
        for reference in DatabaseListStore.databases where reference.autoFillEnabled {
            guard let source = reference.keyFileBookmarkData, let bookmark = makeBookmark(source) else { continue }
            grants[reference.id.uuidString] = Grant(source: digest(source), bookmark: bookmark)
        }
        store(grants)
    }

    static func remove(for id: UUID) {
        var grants = load()
        guard grants.removeValue(forKey: id.uuidString) != nil else { return }
        store(grants)
    }

    /// The key file, if access was handed over for the one the list names now.
    static func resolveURL(for reference: DatabaseReference) -> URL? {
        guard let source = reference.keyFileBookmarkData,
              let grant = load()[reference.id.uuidString], grant.source == digest(source) else { return nil }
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

    private static func load() -> [String: Grant] {
        guard let data = AppGroupContainer.defaults.data(forKey: defaultsKey) else { return [:] }
        return (try? PropertyListDecoder().decode([String: Grant].self, from: data)) ?? [:]
    }

    private static func store(_ grants: [String: Grant]) {
        guard !grants.isEmpty, let data = try? PropertyListEncoder().encode(grants) else {
            AppGroupContainer.defaults.removeObject(forKey: defaultsKey)
            return
        }
        AppGroupContainer.defaults.set(data, forKey: defaultsKey)
    }
}
#endif
