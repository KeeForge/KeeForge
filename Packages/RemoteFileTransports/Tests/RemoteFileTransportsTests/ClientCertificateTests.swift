import Foundation
import Network
import os
import RemoteFileTransportsTestSupport
import Security
import XCTest
@testable import RemoteFileTransports

final class WebDAVClientIdentityTests: XCTestCase {
    private func identity(
        _ data: Data,
        passphrase: String = ClientCertificateFixtures.passphrase
    ) throws -> WebDAVClientIdentity {
        try WebDAVClientIdentity(pkcs12: data, passphrase: passphrase)
    }

    func testReadsNameAndExpiry() throws {
        let client = try identity(ClientCertificateFixtures.client)
        XCTAssertEqual(client.name, "KeeForge Test Client")
        XCTAssertFalse(client.isExpired())
        let expiry = try XCTUnwrap(client.notValidAfter)
        XCTAssertFalse(client.isExpired(at: expiry))
        XCTAssertTrue(client.isExpired(at: expiry.addingTimeInterval(1)))

        let expired = try identity(ClientCertificateFixtures.expired)
        XCTAssertEqual(expired.notValidAfter, Date(timeIntervalSince1970: 1_609_459_200))
        XCTAssertTrue(expired.isExpired())
    }

    func testKeepsIntermediatesWithoutTheLeaf() throws {
        XCTAssertTrue(try identity(ClientCertificateFixtures.client).intermediates.isEmpty)
        let names = try identity(ClientCertificateFixtures.clientWithChain).intermediates
            .map { SecCertificateCopySubjectSummary($0) as String? }
        XCTAssertEqual(names, ["KeeForge Test CA"])
    }

    func testRejectsWrongPassphraseMalformedDataAndMissingKey() {
        let cases: [(Data, String, WebDAVClientIdentityError)] = [
            (ClientCertificateFixtures.client, "wrong", .wrongPassphrase),
            (ClientCertificateFixtures.client, "", .wrongPassphrase),
            (ClientCertificateFixtures.client.prefix(200), "test", .unreadable),
            (Data("not a certificate".utf8), "test", .unreadable),
            (Data(), "test", .unreadable),
            (ClientCertificateFixtures.certificateOnly, "test", .noIdentity),
        ]
        for (data, passphrase, expected) in cases {
            XCTAssertThrowsError(try identity(data, passphrase: passphrase)) {
                XCTAssertEqual($0 as? WebDAVClientIdentityError, expected)
            }
        }
    }

    func testImportStaysOutOfTheKeychain() throws {
        _ = try identity(ClientCertificateFixtures.client)
        let query: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnRef: true,
        ]
        var found: CFTypeRef?
        SecItemCopyMatching(query as CFDictionary, &found)
        let names = (found as? [SecCertificate] ?? []).map { SecCertificateCopySubjectSummary($0) as String? }
        XCTAssertFalse(names.contains("KeeForge Test Client"))
    }
}

final class ClientCertificateChallengeTests: XCTestCase {
    private func delegate(origin: String?) throws -> WebDAVSessionDelegate {
        guard let origin else { return WebDAVSessionDelegate() }
        let identity = try WebDAVClientIdentity(
            pkcs12: ClientCertificateFixtures.client,
            passphrase: ClientCertificateFixtures.passphrase
        )
        let url = try WebDAVURL.normalizedBaseURL(from: origin, allowsUnencryptedHTTP: true)
        return WebDAVSessionDelegate(clientCertificate: .init(identity: identity, origin: url))
    }

    private func space(
        _ host: String,
        port: Int = 443,
        scheme: String = "https",
        method: String = NSURLAuthenticationMethodClientCertificate
    ) -> URLProtectionSpace {
        URLProtectionSpace(host: host, port: port, protocol: scheme, realm: nil, authenticationMethod: method)
    }

    func testPresentsTheIdentityToItsOwnOrigin() throws {
        let cases: [(origin: String, space: URLProtectionSpace)] = [
            ("https://dav.example.com/files/", space("dav.example.com")),
            ("https://DAV.example.com/files/", space("Dav.Example.com")),
            ("https://dav.example.com:8443/", space("dav.example.com", port: 8443)),
            ("https://[::1]:8443/", space("::1", port: 8443)),
            ("https://bücher.example/", space("xn--bcher-kva.example")),
        ]
        for (origin, space) in cases {
            let (disposition, credential) = try delegate(origin: origin).answer(to: space)
            XCTAssertEqual(disposition, .useCredential, origin)
            XCTAssertNotNil(credential?.identity, origin)
            XCTAssertEqual(credential?.persistence, URLCredential.Persistence.none)
        }
    }

    func testNeverPresentsTheIdentityElsewhere() throws {
        let proxy = URLProtectionSpace(
            proxyHost: "dav.example.com", port: 443, type: NSURLProtectionSpaceHTTPSProxy, realm: nil,
            authenticationMethod: NSURLAuthenticationMethodClientCertificate
        )
        let spaces = [
            space("evil.example.com"), space("example.com"), space("dav.example.com.evil.com"),
            space("dav.example.com", port: 8443), space("dav.example.com", scheme: "http"), proxy,
        ]
        for space in spaces {
            let (disposition, credential) = try delegate(origin: "https://dav.example.com/").answer(to: space)
            XCTAssertEqual(disposition, .performDefaultHandling, "\(space)")
            XCTAssertNil(credential, "\(space)")
        }
        let insecure = try delegate(origin: "http://dav.example.com:443/").answer(to: space("dav.example.com"))
        XCTAssertNil(insecure.1)
    }

    func testWithoutAnIdentityTheHandshakeContinues() throws {
        let (disposition, credential) = try delegate(origin: nil).answer(to: space("dav.example.com"))
        XCTAssertEqual(disposition, .performDefaultHandling)
        XCTAssertNil(credential)
    }

    func testServerTrustAndPasswordChallengesKeepSystemHandling() throws {
        for method in [NSURLAuthenticationMethodServerTrust, NSURLAuthenticationMethodHTTPBasic] {
            let delegate = try delegate(origin: "https://dav.example.com/")
            let (disposition, credential) = delegate.answer(to: space("dav.example.com", method: method))
            XCTAssertEqual(disposition, .performDefaultHandling)
            XCTAssertNil(credential)
            XCTAssertNil(delegate.clientCertificateFailure(for: URLError(.secureConnectionFailed), method: "GET"))
        }
    }

    func testFailureAfterACertificateRequestNamesTheCertificate() throws {
        for (origin, expected) in [
            (nil, WebDAVError.clientCertificateRequired),
            ("https://dav.example.com/", .clientCertificateRejected),
        ] {
            let delegate = try delegate(origin: origin)
            XCTAssertNil(delegate.clientCertificateFailure(for: URLError(.networkConnectionLost), method: "GET"))
            XCTAssertEqual(delegate.clientCertificateFailure(for: URLError(.clientCertificateRequired), method: "GET"), expected)

            _ = delegate.answer(to: space("dav.example.com"))

            XCTAssertEqual(delegate.clientCertificateFailure(for: URLError(.networkConnectionLost), method: "PROPFIND"),
                           .connectionLostAfterClientCertificateRequest)
            XCTAssertEqual(delegate.clientCertificateFailure(for: URLError(.secureConnectionFailed), method: "PUT"), expected)
            XCTAssertNil(delegate.clientCertificateFailure(for: URLError(.networkConnectionLost), method: "PUT"))
            XCTAssertNil(delegate.clientCertificateFailure(for: URLError(.timedOut), method: "GET"))
            XCTAssertNil(delegate.clientCertificateFailure(for: URLError(.serverCertificateUntrusted), method: "GET"))
        }
    }
}

final class ClientCertificateTransportTests: XCTestCase {
    private let credential = WebDAVClient.Credential(username: "alice", password: "s3cr3t")

    private func clientIdentity() throws -> WebDAVClientIdentity {
        try WebDAVClientIdentity(
            pkcs12: ClientCertificateFixtures.client,
            passphrase: ClientCertificateFixtures.passphrase
        )
    }

    /// nginx's wording, from `ngx_http_special_response.c`.
    func testNginxRefusalPagesNameTheCertificate() async throws {
        let pages = ["400 No required SSL certificate was sent", "400 The SSL certificate error"]
        for page in pages {
            let server = try await LoopbackHTTPServer { _, _ in
                LoopbackHTTPServer.response(status: "400 Bad Request", body: Data("<title>\(page)</title>".utf8))
            }
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))
            let transports: [(WebDAVClient.Transport, WebDAVError)] = try [
                (WebDAVClient.liveTransport(), .clientCertificateRequired),
                (WebDAVClient.liveTransport(presenting: clientIdentity(), to: url), .clientCertificateRejected),
            ]
            for (transport, expected) in transports {
                do {
                    _ = try await WebDAVClient(transport: transport).probe(url: url, credential: credential)
                    XCTFail("expected a throw")
                } catch {
                    XCTAssertEqual(error as? WebDAVError, expected, page)
                }
            }
        }
    }

    func testOtherBadRequestsStayResponses() async throws {
        let server = try await LoopbackHTTPServer { _, _ in
            LoopbackHTTPServer.response(status: "400 Bad Request", body: Data("Bad Request".utf8))
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))
        let response = try await WebDAVClient(transport: WebDAVClient.liveTransport())
            .probe(url: url, credential: credential)
        XCTAssertEqual(response.statusCode, 400)
        XCTAssertFalse(WebDAVClient.isClientCertificateRefusal(
            statusCode: 403, body: Data("No required SSL certificate was sent".utf8)))
    }

    // MARK: - Handshake

    /// A TLS server that requires a client certificate, optionally refusing every one it gets
    /// or closing the connection without an answer once it has accepted one.
    private func mutualTLSServer(
        accepts: Bool = true,
        answers: Bool = true,
        version: tls_protocol_version_t = .TLSv13
    ) async throws -> LoopbackHTTPServer {
        let identity = try WebDAVClientIdentity(
            pkcs12: ClientCertificateFixtures.server,
            passphrase: ClientCertificateFixtures.passphrase
        )
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        try sec_protocol_options_set_local_identity(security, XCTUnwrap(sec_identity_create(identity.identity)))
        sec_protocol_options_set_min_tls_protocol_version(security, version)
        sec_protocol_options_set_max_tls_protocol_version(security, version)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(security, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            let name = chain?.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
            complete(accepts && name == "KeeForge Test Client")
        }, .global())
        return try await LoopbackHTTPServer(tls: options) { _, _ in
            answers ? LoopbackHTTPServer.response(status: "207 Multi-Status") : Data()
        }
    }

    /// Runs one request through the production delegate and returns its status or failure.
    private func send(to server: LoopbackHTTPServer, identity: WebDAVClientIdentity?) async throws -> Result<Int, WebDAVError> {
        let url = try XCTUnwrap(URL(string: "https://localhost:\(server.port)/"))
        let delegate = WebDAVSessionDelegate(clientCertificate: identity.map { .init(identity: $0, origin: url) })
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        do {
            // As the live transport does it, so the handshake's metrics arrive in the same order.
            let (_, response) = try await session.bytes(for: request, delegate: LocalTrustDelegate(delegate))
            return try .success(XCTUnwrap(response as? HTTPURLResponse).statusCode)
        } catch let error as URLError {
            return .failure(delegate.clientCertificateFailure(for: error, method: "PROPFIND") ?? WebDAVError(error))
        }
    }

    func testHandshakePresentsTheCertificateWithAndWithoutAChain() async throws {
        for version: tls_protocol_version_t in [.TLSv12, .TLSv13] {
            let server = try await mutualTLSServer(version: version)
            for file in [ClientCertificateFixtures.client, ClientCertificateFixtures.clientWithChain] {
                let identity = try WebDAVClientIdentity(pkcs12: file, passphrase: ClientCertificateFixtures.passphrase)
                let result = try await send(to: server, identity: identity)
                XCTAssertEqual(result, .success(207))
            }
        }
    }

    /// Under TLS 1.3 the refusal follows the handshake, and the system reports only a lost connection.
    func testMissingAndRefusedCertificatesAreNamedWhereTheHandshakeFails() async throws {
        for (version, missing, refused): (tls_protocol_version_t, WebDAVError, WebDAVError) in [
            (.TLSv12, .clientCertificateRequired, .clientCertificateRejected),
            (.TLSv13, .connectionLostAfterClientCertificateRequest, .connectionLostAfterClientCertificateRequest),
        ] {
            let without = try await send(to: mutualTLSServer(version: version), identity: nil)
            XCTAssertEqual(without, .failure(missing), "\(version.rawValue)")
            let with = try await send(to: mutualTLSServer(accepts: false, version: version), identity: clientIdentity())
            XCTAssertEqual(with, .failure(refused), "\(version.rawValue)")
        }
    }

    func testConnectionDroppedAfterTheCertificateWasAcceptedDoesNotBlameIt() async throws {
        for (version, expected): (tls_protocol_version_t, WebDAVError) in [
            (.TLSv12, .offline(.networkConnectionLost)),
            (.TLSv13, .connectionLostAfterClientCertificateRequest),
        ] {
            let server = try await mutualTLSServer(answers: false, version: version)
            let dropped = try await send(to: server, identity: clientIdentity())
            XCTAssertEqual(dropped, .failure(expected), "\(version.rawValue)")
            XCTAssertEqual(server.requestHeads.count, 1, "the server must have accepted the certificate")
        }
    }
}

/// Trusts the loopback server's self-signed chain and leaves every other challenge to the production delegate.
private final class LocalTrustDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let production: WebDAVSessionDelegate

    init(_ production: WebDAVSessionDelegate) {
        self.production = production
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.host == "localhost", let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            production.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        production.urlSession(session, task: task, didFinishCollecting: metrics)
    }
}
