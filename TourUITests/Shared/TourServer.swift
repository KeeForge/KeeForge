import Foundation

/// Client for `scripts/release-tour/server.py`, which must be running on this machine.
enum TourServer {
    private final class Reply: @unchecked Sendable { var data: Data?; var error: Error? }

    @discardableResult
    static func call(_ action: String, _ parameters: [String: String] = [:]) throws -> [String: Any] {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = 47824
        components.path = "/" + action
        components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw TourFailure("bad request \(action)") }
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "X-KeeForge-Tour")

        let reply = Reply()
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, _, error in
            reply.data = data
            reply.error = error
            done.signal()
        }.resume()
        done.wait()
        if let error = reply.error {
            throw TourFailure("no release-tour server (start scripts/release-tour/server.py): \(error.localizedDescription)")
        }
        let object = try JSONSerialization.jsonObject(with: reply.data ?? Data()) as? [String: Any] ?? [:]
        if let message = object["error"] as? String { throw TourFailure("\(action): \(message)") }
        return object
    }

    /// Whether `path`, as `entries` lists it, is an entry titled `title`: `Group/Title`, or just `Title` in the root.
    static func path(_ path: String, isEntry title: String) -> Bool { path == title || path.hasSuffix("/" + title) }

    /// The servers a session can have. The raw value is the server's name in `server.py` and in `checklist.json`.
    enum Service: String {
        case webdav, nextcloud, ftp

        /// What the app calls it, in its Add Database menu and its Connect to Server window.
        var name: String { ["webdav": "WebDAV", "nextcloud": "Nextcloud", "ftp": "FTP"][rawValue] ?? rawValue }
        /// Nextcloud shares WebDAV's form.
        var formPrefix: String { self == .ftp ? "ftp.connect" : "webdav.connect" }
        var unencryptedToggle: String { formPrefix + (self == .ftp ? ".allow-unencrypted-toggle" : ".allow-http-toggle") }
    }

    /// A server of this test's own, with seeded databases.
    struct Session: Codable {
        let service: String
        let id: String
        let url: String
        let user: String
        let password: String
        let files: String
        let exports: String

        /// `dav` (on the server) and `files` (on this machine) map a file name to its fixture, or to `large` for the 25 MB database.
        init(service: Service = .webdav, dav: [String: String] = [:], files: [String: String] = [:]) throws {
            func list(_ names: [String: String]) -> String { names.map { "\($0.value):\($0.key)" }.joined(separator: ",") }
            let reply = try TourServer.call("open", ["service": service.rawValue, "dav": list(dav), "files": list(files)])
            func field(_ name: String) throws -> String {
                guard let value = reply[name] as? String else { throw TourFailure("the server's reply has no \(name)") }
                return value
            }
            self.service = service.rawValue
            id = try field("id")
            url = try field("url")
            user = try field("user")
            password = try field("password")
            self.files = try field("files")
            exports = try field("exports")
        }

        func setOnline(_ online: Bool) throws { try call(online ? "server-up" : "server-down") }

        /// File names on the server with their SHA-256.
        func remoteFiles() throws -> [String: String] { try call("list")["files"] as? [String: String] ?? [:] }

        /// A database's entry paths, read by KeePassXC.
        func entries(of file: String, in folder: String = "dav") throws -> [String] {
            try call("entries", ["file": file, "in": folder])["entries"] as? [String] ?? []
        }

        /// The newest database the app exported to `exports`, read by KeePassXC.
        func exportedEntries() throws -> [String] { try call("exported")["entries"] as? [String] ?? [] }

        /// Another program adds an entry to the file on the server.
        func addEntryElsewhere(_ title: String, group: String, file: String) throws {
            try call("add-entry", ["title": title, "group": group, "file": file])
        }

        func close() { _ = try? call("close") }

        @discardableResult
        private func call(_ action: String, _ parameters: [String: String] = [:]) throws -> [String: Any] {
            try TourServer.call(action, parameters.merging(["session": id]) { value, _ in value })
        }
    }
}
