#if os(iOS)
import CryptoKit
import Foundation
@preconcurrency @testable import SwiftyDropbox
@testable import KeeForge

/// Dropbox's HTTP API behind the real SwiftyDropbox client.
final class DropboxStandIn: CloudServiceStandIn {
    let kind = CloudProviderKind.dropbox
    let fileID = "/vault.kdbx"
    let provider: CloudProvider
    private let file: StandInFile
    private let host = "dropbox-\(UUID().uuidString.lowercased()).invalid"

    init(bytes: Data) {
        let file = StandInFile(bytes)
        self.file = file
        let address = "https://\(host)"
        provider = DropboxCloudProvider(clientForAccount: { _ in
            var configuration = NetworkSessionConfiguration(kind: .default)
            configuration.urlSessionConfiguration.protocolClasses = [StandInURLProtocol.self]
            return DropboxClient(transportClient: DropboxTransportClientImpl(accessToken: "stand-in",
                baseHosts: BaseHosts(apiHost: address, contentHost: address, notifyHost: address), sessionConfiguration: configuration))
        })
        StandInURLProtocol.serve(host) { try Self.respond(to: $0, file: file) }
    }

    var bytes: Data { file.snapshot.bytes }
    func saveElsewhere(_ data: Data) { file.replace(data) }
    func close() { StandInURLProtocol.stopServing(host) }

    private static func revision(_ generation: Int) -> String { String(format: "%015x", generation) }

    private static func metadata(_ bytes: Data, _ generation: Int) throws -> Data {
        // One block, so the content hash is the hash of that block's hash.
        let hash = SHA256.hash(data: Data(SHA256.hash(data: bytes))).map { String(format: "%02x", $0) }.joined()
        return try JSONSerialization.data(withJSONObject: [
            ".tag": "file", "name": "vault.kdbx", "id": "id:standin", "path_lower": "/vault.kdbx", "path_display": "/vault.kdbx",
            "client_modified": "2026-01-01T00:00:00Z", "server_modified": "2026-01-01T00:00:00Z",
            "rev": revision(generation), "size": bytes.count, "content_hash": hash,
        ])
    }

    private static func respond(to request: URLRequest, file: StandInFile) throws -> StandInURLProtocol.Reply {
        let current = file.snapshot
        let path = request.url?.path ?? ""
        if path.hasSuffix("/files/get_metadata") {
            return .init(status: 200, body: try metadata(current.bytes, current.generation))
        }
        if path.hasSuffix("/files/download") {
            let result = String(decoding: try metadata(current.bytes, current.generation), as: UTF8.self)
            return .init(status: 200, headers: ["Dropbox-API-Result": result], body: current.bytes)
        }
        if path.hasSuffix("/files/upload") {
            let argument = Data((request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? "").utf8)
            let mode = (try JSONSerialization.jsonObject(with: argument) as? [String: Any])?["mode"] as? [String: Any]
            let expected = (mode?["update"] as? String).map { Int($0, radix: 16) ?? -1 }
            let body = request.standInBody
            guard let written = file.write(body, over: expected) else {
                return .init(status: 409, body: Data(#"{"error_summary":"path/conflict/file/","error":{".tag":"path","reason":{".tag":"conflict","conflict":{".tag":"file"}},"upload_session_id":"standin"}}"#.utf8))
            }
            return .init(status: 200, body: try metadata(body, written))
        }
        return .init(status: 404)
    }
}

/// Microsoft Graph's drive endpoints behind the real OneDrive provider.
final class OneDriveStandIn: CloudServiceStandIn {
    let kind = CloudProviderKind.oneDrive
    let fileID = "/vault.kdbx"
    let provider: CloudProvider
    private let file: StandInFile
    private let session: URLSession
    private let token = UUID().uuidString

    init(bytes: Data) {
        let file = StandInFile(bytes)
        self.file = file
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandInURLProtocol.self]
        session = URLSession(configuration: configuration)
        provider = OneDriveCloudProvider(session: session, tokenProvider: { [token] _ in token })
        StandInURLProtocol.serve(token) { try Self.respond(to: $0, file: file) }
    }

    var bytes: Data { file.snapshot.bytes }
    func saveElsewhere(_ data: Data) { file.replace(data) }
    func close() {
        session.invalidateAndCancel()
        StandInURLProtocol.stopServing(token)
    }

    private static func respond(to request: URLRequest, file: StandInFile) throws -> StandInURLProtocol.Reply {
        func item(_ bytes: Data, _ generation: Int) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "id": "standin", "name": "vault.kdbx", "size": bytes.count, "cTag": "c-\(generation)", "eTag": "e-\(generation)",
                "lastModifiedDateTime": "2026-01-01T00:00:00Z", "file": [String: Any](),
            ])
        }
        let current = file.snapshot
        let isContent = request.url?.path.hasSuffix("/content") == true
        switch request.httpMethod {
        case "PUT" where isContent:
            let body = request.standInBody
            let expected = request.value(forHTTPHeaderField: "If-Match").map { Int($0.dropFirst(2)) ?? -1 }
            guard let written = file.write(body, over: expected) else {
                return .init(status: 412, body: Data(#"{"error":{"code":"preconditionFailed","message":"changed"}}"#.utf8))
            }
            return .init(status: 200, body: try item(body, written))
        case "GET":
            return .init(status: 200, body: isContent ? current.bytes : try item(current.bytes, current.generation))
        default:
            return .init(status: 405)
        }
    }
}

/// Answers requests for a registered host, or carrying a registered bearer token, and no others.
final class StandInURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply { var status: Int; var headers: [String: String] = [:]; var body = Data() }
    typealias Responder = @Sendable (URLRequest) throws -> Reply

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var responders: [String: Responder] = [:]
    }
    private static let registry = Registry()

    static func serve(_ key: String, _ responder: @escaping Responder) {
        registry.lock.withLock { registry.responders[key] = responder }
    }
    static func stopServing(_ key: String) { registry.lock.withLock { registry.responders[key] = nil } }

    private static func responder(for request: URLRequest) -> Responder? {
        let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        return registry.lock.withLock { registry.responders[request.url?.host ?? ""] ?? registry.responders[token ?? ""] }
    }

    override class func canInit(with request: URLRequest) -> Bool { responder(for: request) != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let url = request.url, let respond = Self.responder(for: request) else { throw URLError(.unsupportedURL) }
            let reply = try respond(request)
            guard let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"].merging(reply.headers) { $1 }) else { throw URLError(.badServerResponse) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
#endif
