import RemoteFileTransports
import os
import XCTest
@testable import KeeForge

/// Client certificates in `WebDAVCloudProvider`: which client each operation uses, what is
/// stored, and the messages. The challenge itself is tested in `Packages/RemoteFileTransports`.
final class WebDAVClientCertificateProviderTests: XCTestCase {
    private static let base = "https://dav.example.com/files/"
    private let certificate = WebDAVClientCertificate(
        pkcs12: ClientCertificateFixtures.client, passphrase: ClientCertificateFixtures.passphrase)
    private let expired = WebDAVClientCertificate(
        pkcs12: ClientCertificateFixtures.expired, passphrase: ClientCertificateFixtures.passphrase)
    private let providerID = CloudProviderKind.webDAV.rawValue
    private var accountIDs: [String] = []

    override func setUp() {
        super.setUp()
        CloudAccountStore.clearAll()
    }

    override func tearDown() {
        for id in accountIDs { _ = CloudTokenStore.deleteToken(provider: providerID, accountId: id) }
        accountIDs = []
        CloudAccountStore.clearAll()
        super.tearDown()
    }

    // MARK: - Routing

    func testEveryOperationUsesTheAccountsOwnCertificateClient() async throws {
        let server = StubServer()
        let provider = server.provider(credential: credential(certificate))

        _ = try await provider.listFiles(accountId: "a", path: nil, query: nil, includesAllFiles: true)
        _ = try await provider.getMetadata(accountId: "a", fileId: "/vault.kdbx")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).kdbx")
        defer { try? FileManager.default.removeItem(at: copy) }
        _ = try await provider.download(accountId: "a", fileId: "/vault.kdbx", to: copy) { _ in }
        _ = try await provider.upload(accountId: "a", fileId: "/vault.kdbx", data: Data([1]), expectedRev: nil) { _ in }
        server.status = 412
        _ = try? await provider.upload(accountId: "a", fileId: "/vault.kdbx", data: Data([1]), expectedRev: "\"1\"") { _ in }
        server.status = 201
        _ = try await provider.createFile(accountId: "a", path: "/new.kdbx", data: Data([1])) { _ in }

        XCTAssertEqual(server.plainMethods, [])
        XCTAssertEqual(server.certificateMethods, [
            "PROPFIND", "PROPFIND", "GET", "PUT", "PUT", "HEAD", "PROPFIND", "PUT",
        ])
        XCTAssertEqual(Set(server.origins), [Self.base])
        XCTAssertEqual(Set(server.names), ["KeeForge Test Client"])
    }

    func testAccountWithoutACertificateNeverBuildsACertificateClient() async throws {
        let server = StubServer()
        let provider = server.provider(credential: credential(nil))

        _ = try await provider.getMetadata(accountId: "a", fileId: "/vault.kdbx")

        XCTAssertEqual(server.plainMethods, ["PROPFIND"])
        XCTAssertEqual(server.certificateMethods, [])
    }

    func testCertificateIsRefusedForAnHTTPAccountBeforeAnyRequest() async throws {
        let server = StubServer()
        let provider = server.provider(credential: WebDAVCredential(
            serverURL: "http://dav.example.com/", username: "alex", password: "x", clientCertificate: certificate))

        await assertFails("A client certificate needs an https:// server address.") {
            _ = try await provider.getMetadata(accountId: "a", fileId: "/vault.kdbx")
        }
        XCTAssertEqual(server.plainMethods + server.certificateMethods, [])
    }

    func testUnreadableStoredCertificateProvesAnUploadWasNotSent() async throws {
        let server = StubServer()
        let provider = server.provider(credential: credential(
            WebDAVClientCertificate(pkcs12: Data("broken".utf8), passphrase: "test")))

        do {
            _ = try await provider.upload(accountId: "a", fileId: "/v.kdbx", data: Data(), expectedRev: nil) { _ in }
            XCTFail("expected a throw")
        } catch let failure as CloudUploadFailure {
            XCTAssertTrue(failure.provesNoCommit)
        }
        XCTAssertEqual(server.plainMethods + server.certificateMethods, [])
    }

    // MARK: - Messages

    /// A lost connection proves no refusal, but an expired certificate is worth naming.
    private var lostConnectionCases: [(WebDAVClientCertificate?, WebDAVError, String)] {
        let lost = "The connection was lost after the server asked for a client certificate. Try again. If this keeps happening, choose a certificate that this server accepts when you connect, or in KeeForge's settings."
        return [
            (certificate, .connectionLostAfterClientCertificateRequest, lost),
            (nil, .connectionLostAfterClientCertificateRequest, lost),
            (expired, .connectionLostAfterClientCertificateRequest,
             "The client certificate for this server has expired. Choose a new one when you connect, or in KeeForge's settings."),
        ]
    }

    func testRefusalMessagesTellExpiredRejectedAndMissingApart() async throws {
        let cases: [(WebDAVClientCertificate?, WebDAVError, String)] = [
            (expired, .clientCertificateRejected,
             "The client certificate for this server has expired. Choose a new one when you connect, or in KeeForge's settings."),
            (certificate, .clientCertificateRejected,
             "Could not establish a secure connection. The server rejected the client certificate. Choose one that this server accepts when you connect, or in KeeForge's settings."),
            (nil, .clientCertificateRequired,
             "Could not establish a secure connection. The server requires a client certificate. Choose one when you connect, or in KeeForge's settings."),
        ]
        for (certificate, failure, message) in cases + lostConnectionCases {
            let server = StubServer()
            server.failure = failure
            let provider = server.provider(credential: credential(certificate))
            await assertFails(message) { _ = try await provider.getMetadata(accountId: "a", fileId: "/v.kdbx") }
        }
    }

    func testExpiredCertificateIsStillOfferedToAServerThatAcceptsIt() async throws {
        let server = StubServer()
        _ = try await server.provider(credential: credential(expired)).getMetadata(accountId: "a", fileId: "/v.kdbx")
        XCTAssertEqual(server.certificateMethods, ["PROPFIND"])
    }

    // MARK: - Storage

    func testConnectStoresTheCertificateAndReconnectKeepsIt() async throws {
        let server = StubServer()
        let provider = server.provider()
        let account = try await connect(provider, password: "first", certificate: certificate)
        XCTAssertEqual(try stored(account.id).clientCertificate, certificate)

        _ = try await connect(provider, password: "second", certificate: nil)

        XCTAssertEqual(try stored(account.id).password, "second")
        XCTAssertEqual(try stored(account.id).clientCertificate, certificate)
        XCTAssertEqual(server.plainMethods, [])

        let other = try await connect(provider, server: "https://other.example.com/files/", password: "x", certificate: nil)
        XCTAssertNil(try stored(other.id).clientCertificate)
        XCTAssertEqual(server.plainMethods, ["PROPFIND"])
    }

    func testConnectWithAWrongPassphraseSendsAndStoresNothing() async throws {
        let server = StubServer()
        let provider = server.provider()
        let wrong = WebDAVClientCertificate(pkcs12: ClientCertificateFixtures.client, passphrase: "wrong")

        await assertFails("The passphrase doesn't open this certificate file. Check it and try again.") {
            _ = try await provider.connect(WebDAVConnectionConfiguration(
                serverURL: Self.base, username: "alex", password: "x", clientCertificate: wrong))
        }
        XCTAssertEqual(server.plainMethods + server.certificateMethods, [])
        XCTAssertTrue(CloudAccountStore.accounts.isEmpty)
    }

    func testReplacingShowingAndRemovingTheCertificate() async throws {
        let server = StubServer()
        let provider = server.provider()
        let account = try await connect(provider, password: "secret", certificate: nil)
        let none = try await provider.clientCertificateDetails(accountId: account.id)
        XCTAssertNil(none)

        try await provider.setClientCertificate(certificate, accountId: account.id)
        let details = try await provider.clientCertificateDetails(accountId: account.id)
        XCTAssertEqual(details?.name, "KeeForge Test Client")
        XCTAssertEqual(details?.isExpired, false)
        XCTAssertEqual(try stored(account.id).password, "secret")

        // A certificate the server refuses must not replace the one that works.
        server.failure = .clientCertificateRejected
        do {
            try await provider.setClientCertificate(expired, accountId: account.id)
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(try stored(account.id).clientCertificate, certificate)

        // Removing needs no server.
        try await provider.removeClientCertificate(accountId: account.id)
        XCTAssertEqual(try stored(account.id), WebDAVCredential(
            serverURL: Self.base, username: "alex", password: "secret", clientCertificate: nil))
    }

    func testReconnectingKeepsACertificateChangedMeanwhile() async throws {
        let server = StubServer()
        let provider = server.provider()
        let account = try await connect(provider, password: "first", certificate: certificate)
        let replacement = WebDAVClientCertificate(
            pkcs12: ClientCertificateFixtures.clientWithChain, passphrase: ClientCertificateFixtures.passphrase)
        let accountID = account.id
        for (change, password) in [(replacement as WebDAVClientCertificate?, "second"), (nil, "third")] {
            // As another window's certificate sheet would, while this connection is being checked.
            server.onRequest = { [providerID] in
                guard let data = CloudTokenStore.tokenData(provider: providerID, accountId: accountID),
                      var credential = try? JSONDecoder().decode(WebDAVCredential.self, from: data) else { return }
                credential.clientCertificate = change
                guard let payload = try? JSONEncoder().encode(credential) else { return }
                _ = CloudTokenStore.setTokenData(payload, provider: providerID, accountId: accountID)
            }

            _ = try await connect(provider, password: password, certificate: nil)

            XCTAssertEqual(try stored(accountID).clientCertificate, change)
            XCTAssertEqual(try stored(accountID).password, password)
        }
    }

    func testReplacingNeverRestoresAnAccountSignedOutMeanwhile() async throws {
        let server = StubServer()
        let provider = server.provider()
        let account = try await connect(provider, password: "secret", certificate: nil)
        server.onRequest = { provider.signOut(accountId: account.id) }

        do {
            try await provider.setClientCertificate(certificate, accountId: account.id)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? CloudProviderError, .notAuthenticated)
        }
        XCTAssertNil(CloudTokenStore.tokenData(provider: providerID, accountId: account.id))
    }

    func testSignOutBetweenReadingAndWritingLeavesNoCredential() async throws {
        let server = StubServer()
        let account = try await connect(server.provider(), password: "secret", certificate: certificate)
        let credential = try stored(account.id)
        let signedOut = DispatchSemaphore(value: 0)
        let finished = expectation(description: "signed out")
        let provider = OSAllocatedUnfairLock<WebDAVCloudProvider?>(initialState: nil)
        let racing = WebDAVCloudProvider(client: WebDAVClient { _ in throw URLError(.notConnectedToInternet) }, credentialLoader: { id in
            let current = provider.withLock { $0 }
            DispatchQueue.global().async {
                current?.signOut(accountId: id)
                signedOut.signal()
                finished.fulfill()
            }
            // Long enough for an unguarded sign-out to finish before the write.
            _ = signedOut.wait(timeout: .now() + 0.5)
            return credential
        })
        provider.withLock { $0 = racing }

        try? await racing.removeClientCertificate(accountId: account.id)

        await fulfillment(of: [finished], timeout: 5)
        XCTAssertNil(CloudTokenStore.tokenData(provider: providerID, accountId: account.id))
    }

    func testCredentialStoredByAnEarlierVersionStillDecodes() throws {
        let json = Data(#"{"serverURL":"https://dav.example.com/","username":"alex","password":"x"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(WebDAVCredential.self, from: json).clientCertificate)
    }

    func testDescriptionsCarryNoPassphraseOrKey() {
        let secret = WebDAVClientCertificate(pkcs12: Data("key bytes".utf8), passphrase: "correct horse")
        let configuration = WebDAVConnectionConfiguration(
            serverURL: Self.base, username: "alex", password: "x", clientCertificate: secret)
        var dumped = ""
        dump(configuration, to: &dumped)
        for text in ["\(secret)", String(reflecting: secret), "\(configuration)", String(reflecting: configuration), dumped] {
            XCTAssertFalse(text.contains("correct horse"), text)
            XCTAssertFalse(text.contains("9 bytes"), text)
        }
    }

    // MARK: - Helpers

    private func credential(_ certificate: WebDAVClientCertificate?) -> WebDAVCredential {
        WebDAVCredential(serverURL: Self.base, username: "alex", password: "x", clientCertificate: certificate)
    }

    private func connect(
        _ provider: WebDAVCloudProvider,
        server: String = WebDAVClientCertificateProviderTests.base,
        password: String,
        certificate: WebDAVClientCertificate?
    ) async throws -> CloudAccount {
        guard CloudTokenStore.setTokenData(Data("x".utf8), provider: providerID, accountId: "webdav-keychain-probe") else {
            throw XCTSkip("Keychain writes are unavailable in the current test host.")
        }
        _ = CloudTokenStore.deleteToken(provider: providerID, accountId: "webdav-keychain-probe")
        let account = try await provider.connect(WebDAVConnectionConfiguration(
            serverURL: server, username: "alex", password: password, clientCertificate: certificate))
        accountIDs.append(account.id)
        return account
    }

    private func stored(_ accountID: String) throws -> WebDAVCredential {
        let data = try XCTUnwrap(CloudTokenStore.tokenData(provider: providerID, accountId: accountID))
        return try JSONDecoder().decode(WebDAVCredential.self, from: data)
    }

    private func assertFails(
        _ message: String, file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("expected a throw", file: file, line: line)
        } catch {
            guard Locale.current.language.languageCode?.identifier == "en" else { return }
            XCTAssertEqual(error as? CloudProviderError, .unknown(message), file: file, line: line)
        }
    }
}

/// Answers both of the provider's clients and records which one each request came through.
private final class StubServer: @unchecked Sendable {
    private struct State {
        var status = 207
        var failure: WebDAVError?
        var onRequest: (@Sendable () -> Void)?
        var plain: [String] = []
        var certificate: [String] = []
        var origins: [String] = []
        var names: [String?] = []
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var status: Int { get { state.withLock { $0.status } } set { state.withLock { $0.status = newValue } } }
    var failure: WebDAVError? { get { state.withLock { $0.failure } } set { state.withLock { $0.failure = newValue } } }
    var onRequest: (@Sendable () -> Void)? {
        get { state.withLock { $0.onRequest } }
        set { state.withLock { $0.onRequest = newValue } }
    }
    var plainMethods: [String] { state.withLock { $0.plain } }
    var certificateMethods: [String] { state.withLock { $0.certificate } }
    var origins: [String] { state.withLock { $0.origins } }
    var names: [String?] { state.withLock { $0.names } }

    /// Without a credential, the provider reads the Keychain as in production.
    func provider(credential: WebDAVCredential? = nil) -> WebDAVCloudProvider {
        let plain = WebDAVClient { try self.respond(to: $0, recording: \.plain) }
        let identityClient: @Sendable (WebDAVClientIdentity, URL) -> WebDAVClient = { identity, origin in
            self.state.withLock {
                $0.origins.append(origin.absoluteString)
                $0.names.append(identity.name)
            }
            return WebDAVClient { try self.respond(to: $0, recording: \.certificate) }
        }
        guard let credential else { return WebDAVCloudProvider(client: plain, identityClient: identityClient) }
        return WebDAVCloudProvider(client: plain, identityClient: identityClient, credentialLoader: { _ in credential })
    }

    private func respond(
        to request: URLRequest, recording path: WritableKeyPath<State, [String]>
    ) throws -> (Data, HTTPURLResponse) {
        let (status, failure, onRequest) = state.withLockUnchecked { state in
            state[keyPath: path].append(request.httpMethod ?? "")
            return (state.status, state.failure, state.onRequest)
        }
        onRequest?()
        if let failure { throw failure }
        let isPropfind = request.httpMethod == "PROPFIND"
        let url = try XCTUnwrap(request.url)
        let body = """
        <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>\(url.path)</d:href><d:propstat>\
        <d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
        """
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: isPropfind && status == 201 ? 404 : status, httpVersion: "HTTP/1.1", headerFields: [:]))
        return (Data(body.utf8), response)
    }
}

@MainActor
final class WebDAVClientCertificateViewModelTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/certificates/alex.p12")

    private func chosenInput() async -> WebDAVClientCertificateInput {
        let input = WebDAVClientCertificateInput { _ in Data("file".utf8) }
        await input.chooseFile(at: file)
        input.passphrase = "open sesame"
        return input
    }

    // MARK: - Input

    func testChosenFileAndPassphraseFormTheCertificateUntilCleared() async {
        let input = await chosenInput()
        XCTAssertEqual(input.fileName, "alex.p12")
        XCTAssertEqual(input.certificate, WebDAVClientCertificate(pkcs12: Data("file".utf8), passphrase: "open sesame"))

        input.clear()

        XCTAssertNil(input.certificate)
        XCTAssertNil(input.fileName)
        XCTAssertEqual(input.passphrase, "")
    }

    func testFileReadFinishingAfterTheFormWentAwayIsDropped() async {
        let gate = AsyncStream<Void>.makeStream()
        let started = expectation(description: "reading")
        let input = WebDAVClientCertificateInput { _ in
            started.fulfill()
            for await _ in gate.stream { break }
            return Data("file".utf8)
        }
        let pick = Task { await input.chooseFile(at: file) }
        await fulfillment(of: [started], timeout: 5)

        input.clear()
        gate.continuation.yield()
        await pick.value

        XCTAssertNil(input.certificate)
    }

    func testOversizedAndMissingFilesAreRefused() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).p12").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        // A new URL per pick, as the file picker makes: a URL caches its file's size.
        var url: URL { URL(fileURLWithPath: path) }
        let input = WebDAVClientCertificateInput()

        await input.chooseFile(at: url)
        XCTAssertNil(input.certificate)
        XCTAssertNotNil(input.errorMessage)

        try Data(count: WebDAVClientCertificateInput.maximumFileSize + 1).write(to: url)
        await input.chooseFile(at: url)
        XCTAssertNil(input.certificate)
        XCTAssertEqual(input.errorMessage, WebDAVClientCertificate.unreadableMessage)

        try ClientCertificateFixtures.client.write(to: url)
        await input.chooseFile(at: url)
        XCTAssertEqual(input.certificate?.pkcs12, ClientCertificateFixtures.client)
        XCTAssertNil(input.errorMessage)
    }

    // MARK: - Connect form

    func testConnectFormPassesTheCertificateAndClearsItAfterwards() async {
        for (result, staysChosen) in [
            (Result<CloudAccount, Error>.success(CloudAccount(id: "a", displayName: "a", provider: "webDAV")), false),
            (.failure(CloudProviderError.notAuthenticated), true),
        ] {
            let connector = CertificateConnector(result: result)
            let form = WebDAVConnectViewModel(connector: connector, clientCertificate: await chosenInput())
            form.serverURL = "https://dav.example.com/"
            form.username = "alex"
            form.password = "secret"

            _ = await form.connect()

            let sent = await connector.certificates
            XCTAssertEqual(sent, [WebDAVClientCertificate(pkcs12: Data("file".utf8), passphrase: "open sesame")])
            XCTAssertEqual(form.clientCertificate.certificate != nil, staysChosen)
            form.cancelPendingConnection()
            XCTAssertNil(form.clientCertificate.certificate)
        }
    }

    // MARK: - Account sheet

    func testSheetLoadsReplacesAndRemoves() async {
        let manager = StubManager()
        let model = WebDAVClientCertificateViewModel(manager: manager, accountID: "a", input: await chosenInput())
        XCTAssertFalse(model.canRemove)
        await model.load()
        XCTAssertEqual(model.stored, .none)
        XCTAssertFalse(model.canRemove)

        let saved = await model.save()

        XCTAssertTrue(saved)
        XCTAssertEqual(model.stored, .certificate(StubManager.details))
        XCTAssertNil(model.input.certificate)
        XCTAssertFalse(model.canSave)

        await model.remove()
        XCTAssertEqual(model.stored, .none)
    }

    func testFailedReplacementKeepsTheStoredCertificateAndTheInput() async {
        let manager = StubManager(details: StubManager.details, failure: .networkUnavailable)
        let model = WebDAVClientCertificateViewModel(manager: manager, accountID: "a", input: await chosenInput())
        await model.load()

        let saved = await model.save()

        XCTAssertFalse(saved)
        XCTAssertEqual(model.errorMessage, CloudProviderError.networkUnavailable.localizedDescription)
        XCTAssertEqual(model.stored, .certificate(StubManager.details))
        XCTAssertTrue(model.canSave)
        model.end()
        XCTAssertNil(model.input.certificate)
    }

    func testUnreadableStoredCertificateCanStillBeRemoved() async {
        let manager = StubManager(loadFailure: .unknown("unreadable"))
        let model = WebDAVClientCertificateViewModel(manager: manager, accountID: "a")
        await model.load()
        XCTAssertEqual(model.stored, .unreadable)
        XCTAssertTrue(model.canRemove)
    }
}

private actor CertificateConnector: WebDAVConnecting {
    private(set) var certificates: [WebDAVClientCertificate?] = []
    private let result: Result<CloudAccount, Error>

    init(result: Result<CloudAccount, Error>) { self.result = result }

    func connect(_ configuration: WebDAVConnectionConfiguration) async throws -> CloudAccount {
        certificates.append(configuration.clientCertificate)
        return try result.get()
    }
}

private actor StubManager: WebDAVClientCertificateManaging {
    static let details = WebDAVClientCertificateDetails(name: "Alex", expirationDate: .distantFuture, isExpired: false)

    private var details: WebDAVClientCertificateDetails?
    private let failure: CloudProviderError?
    private let loadFailure: CloudProviderError?

    init(details: WebDAVClientCertificateDetails? = nil, failure: CloudProviderError? = nil, loadFailure: CloudProviderError? = nil) {
        self.details = details
        self.failure = failure
        self.loadFailure = loadFailure
    }

    func clientCertificateDetails(accountId: String) throws -> WebDAVClientCertificateDetails? {
        if let loadFailure { throw loadFailure }
        return details
    }

    func setClientCertificate(_ certificate: WebDAVClientCertificate, accountId: String) throws {
        if let failure { throw failure }
        details = Self.details
    }

    func removeClientCertificate(accountId: String) throws {
        details = nil
    }
}
