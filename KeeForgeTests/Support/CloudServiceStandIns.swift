import AuthenticationServices
import CryptoKit
import Foundation
import RemoteFileTransports
@testable import KeeForge

/// A cloud service holding one database, reached through the provider the app ships.
protocol CloudService: Sendable {
    var kind: CloudProviderKind { get }
    var accountID: String { get }
    var fileID: String { get }
    var provider: CloudProvider { get }
}

/// Answers like the service on this machine. Uploads check the revision the way the service does, so another
/// device's change is refused rather than overwritten.
protocol CloudServiceStandIn: CloudService, AnyObject {
    func close()
}

extension CloudServiceStandIn {
    var accountID: String { "stand-in" }
}

enum CloudServiceStandIns {
    /// One stand-in per provider this platform offers. A new provider joins the timing tests by being added here.
    static func all(holding bytes: Data) -> [any CloudServiceStandIn] {
        var services: [any CloudServiceStandIn] = [WebDAVStandIn(bytes: bytes), FTPStandIn(bytes: bytes)]
        #if os(iOS)
        services += [DropboxStandIn(bytes: bytes), OneDriveStandIn(bytes: bytes)]
        #endif
        return services
    }
}

/// One file with a revision that changes on every write.
final class StandInFile: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data
    /// 0 while there is no file yet.
    private var generation: Int

    init(_ bytes: Data?) { (stored, generation) = (bytes ?? Data(), bytes == nil ? 0 : 1) }

    var snapshot: (bytes: Data, generation: Int) { lock.withLock { (stored, generation) } }

    /// Writes only over `expected`; nil writes over anything. Returns the new generation, or nil when refused.
    func write(_ bytes: Data, over expected: Int?) -> Int? {
        lock.withLock {
            guard expected == nil || expected == generation else { return nil }
            stored = bytes
            generation += 1
            return generation
        }
    }
}

extension URLRequest {
    /// The body, which URLSession hands a `URLProtocol` as a stream.
    var standInBody: Data {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
        }
    }
}

/// WebDAV with strong ETags, as Nextcloud and Apache answer. Without bytes, the file has yet to be created.
final class WebDAVStandIn: CloudServiceStandIn {
    let kind = CloudProviderKind.webDAV
    let fileID = "/vault.kdbx"
    let provider: CloudProvider

    init(bytes: Data?) {
        let file = StandInFile(bytes)
        provider = WebDAVCloudProvider(client: WebDAVClient(transport: { request in try Self.respond(to: request, file: file) }),
            credentialLoader: { _ in WebDAVCredential(serverURL: "https://dav.example.com/", username: "alex", password: "test") })
    }

    func close() {}

    private static func respond(to request: URLRequest, file: StandInFile) throws -> (Data, HTTPURLResponse) {
        func reply(_ status: Int, _ body: Data = Data(), etag: Int? = nil) throws -> (Data, HTTPURLResponse) {
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: etag.map { ["ETag": "\"\($0)\""] }) else { throw URLError(.badURL) }
            return (body, response)
        }
        let current = file.snapshot
        switch request.httpMethod {
        case "PROPFIND" where current.generation == 0, "GET" where current.generation == 0:
            return try reply(404)
        case "PROPFIND":
            let path = request.url?.path(percentEncoded: true) ?? ""
            let xml = """
            <d:multistatus xmlns:d="DAV:"><d:response><d:href>\(path)</d:href><d:propstat><d:prop>
            <d:getcontentlength>\(current.bytes.count)</d:getcontentlength><d:getetag>"\(current.generation)"</d:getetag>
            <d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
            """
            return try reply(207, Data(xml.utf8))
        case "GET":
            return try reply(200, current.bytes, etag: current.generation)
        case "PUT":
            let create = request.value(forHTTPHeaderField: "If-None-Match") == "*"
            let expected = create ? 0 : request.value(forHTTPHeaderField: "If-Match").map { Int($0.trimmingCharacters(in: ["\""])) ?? -1 }
            guard let written = file.write(request.standInBody, over: expected) else { return try reply(412) }
            return try reply(204, etag: written)
        default:
            return try reply(405)
        }
    }
}

final class FTPStandIn: CloudServiceStandIn {
    let kind = CloudProviderKind.ftp
    let fileID = "/vault.kdbx"
    let provider: CloudProvider
    private let server = FakeFTPServer()

    init(bytes: Data) {
        server.setFile("vault.kdbx", data: bytes)
        provider = FTPCloudProvider(client: server.makeClient(), credentialLoader: { _ in
            FTPCredential(serverURL: "ftp://nas.local/", username: "alex", password: "secret")
        })
    }

    func close() {}
}

/// Passes everything to `base`, and parks the next transfer so a test can do something meanwhile.
final class HeldTransferProvider: CloudProvider, @unchecked Sendable {
    private let base: CloudProvider
    private let lock = NSLock()
    private var downloadGate: SaveGate?
    private var uploadGate: SaveGate?
    private var offline = false

    init(_ base: CloudProvider) { self.base = base }

    /// This device loses its connection; others keep theirs.
    func setOffline(_ isOffline: Bool) { lock.withLock { offline = isOffline } }
    private func requireConnection() throws { if lock.withLock({ offline }) { throw CloudProviderError.networkUnavailable } }

    /// The bytes have arrived but the app has not seen them yet.
    func holdNextDownload(on gate: SaveGate) { lock.withLock { downloadGate = gate } }
    /// The app is sending but nothing has reached the service.
    func holdNextUpload(on gate: SaveGate) { lock.withLock { uploadGate = gate } }

    var id: String { base.id }
    var displayName: String { base.displayName }
    var iconName: String { base.iconName }
    var metadataProbeTransfersContent: Bool { base.metadataProbeTransfersContent }

    @MainActor
    func authenticate(from anchor: ASPresentationAnchor) async throws -> CloudAccount { throw CloudProviderError.authenticationCancelled }
    /// Dropbox and OneDrive answer from their SDK's own account store, which a test never fills.
    func isAuthenticated(accountId: String) -> Bool { true }
    func signOut(accountId: String) {}

    func listFiles(accountId: String, path: String?, query: String?, includesAllFiles: Bool) async throws -> [CloudFile] {
        try requireConnection()
        return try await base.listFiles(accountId: accountId, path: path, query: query, includesAllFiles: includesAllFiles)
    }

    func download(accountId: String, fileId: String, to localURL: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> CloudFileMetadata? {
        try requireConnection()
        let metadata = try await base.download(accountId: accountId, fileId: fileId, to: localURL, progress: progress)
        await pass(lock.withLock { defer { downloadGate = nil }; return downloadGate })
        return metadata
    }

    func getMetadata(accountId: String, fileId: String) async throws -> CloudFileMetadata {
        try requireConnection()
        return try await base.getMetadata(accountId: accountId, fileId: fileId)
    }

    func writeGuarantee(expectedRev: String?, byteCount: Int) -> CloudWriteGuarantee {
        base.writeGuarantee(expectedRev: expectedRev, byteCount: byteCount)
    }

    func revisionIdentifiesContent(_ revision: String?) -> Bool { base.revisionIdentifiesContent(revision) }

    func upload(accountId: String, fileId: String, data: Data, expectedRev: String?,
                progress: @escaping @Sendable (Double) -> Void) async throws -> CloudFileMetadata {
        try requireConnection()
        await pass(lock.withLock { defer { uploadGate = nil }; return uploadGate })
        return try await base.upload(accountId: accountId, fileId: fileId, data: data, expectedRev: expectedRev, progress: progress)
    }

    private func pass(_ gate: SaveGate?) async {
        guard let gate else { return }
        await gate.signalStarted()
        await gate.waitUntilOpen()
    }
}
