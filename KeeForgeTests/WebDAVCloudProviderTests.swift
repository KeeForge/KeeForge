import XCTest
import RemoteFileTransports
@testable import KeeForge

/// Tests for `WebDAVCloudProvider` and its URL/rev helper statics, plus
/// provider behaviors driven by a stubbed-transport `WebDAVClient`.
///
/// Credential-dependent tests seed `CloudTokenStore` directly under a unique
/// accountId and clean up in `tearDown`; if Keychain writes are unavailable in
/// the test host they `XCTSkip` (matching `CloudTokenStoreTests`).
final class WebDAVCloudProviderTests: XCTestCase {
    private let providerId = CloudProviderKind.webDAV.rawValue
    private var seededAccountIds: [String] = []

    override func setUp() {
        super.setUp()
        CloudAccountStore.clearAll()
    }

    override func tearDown() {
        for accountId in seededAccountIds {
            _ = CloudTokenStore.deleteToken(provider: providerId, accountId: accountId)
        }
        seededAccountIds = []
        CloudAccountStore.clearAll()
        super.tearDown()
    }

    // MARK: - accountId

    func testAccountIdIsStableAndSecretFree() throws {
        let base = try WebDAVURL.normalizedBaseURL(from: "https://cloud.example.com/dav/")
        let first = WebDAVURL.accountId(normalizedBaseURL: base, username: "alice")
        let second = WebDAVURL.accountId(normalizedBaseURL: base, username: "alice")

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("webdav-"))
        XCTAssertGreaterThanOrEqual(first.count, 32 + 7)
        // Secret-free: no host / username substrings leak into the hex digest.
        // (Inspect the part after the "webdav-" prefix so the literal "dav" in the
        // prefix doesn't trip the check.)
        let digest = String(first.dropFirst("webdav-".count))
        XCTAssertFalse(digest.contains("cloud.example.com"))
        XCTAssertFalse(digest.contains("alice"))
        XCTAssertFalse(digest.contains("example"))
    }

    func testAccountIdDiffersByUsernameAndBaseURL() throws {
        let baseA = try WebDAVURL.normalizedBaseURL(from: "https://cloud.example.com/dav/")
        let baseB = try WebDAVURL.normalizedBaseURL(from: "https://other.example.com/dav/")

        let alice = WebDAVURL.accountId(normalizedBaseURL: baseA, username: "alice")
        let bob = WebDAVURL.accountId(normalizedBaseURL: baseA, username: "bob")
        let aliceOtherHost = WebDAVURL.accountId(normalizedBaseURL: baseB, username: "alice")

        XCTAssertNotEqual(alice, bob)
        XCTAssertNotEqual(alice, aliceOtherHost)
    }

    // MARK: - fileId ↔ URL round-trip

    func testFileIdURLRoundTripNestedSpacesUnicodePlus() throws {
        // A root base URL makes `serverRelativePath(from: url.path)` a true inverse
        // of `url(forFileId:)` (no base path prefix to strip).
        let base = try XCTUnwrap(URL(string: "https://host.example.com/"))
        let fileIds = [
            "/Vaults/personal.kdbx",
            "/Vaults/My Passwörter.kdbx",
            "/deeply/nested/folder/vault.kdbx",
            "/a+b/c+d.kdbx",
        ]
        for fileId in fileIds {
            let url = WebDAVCloudProvider.url(forFileId: fileId, base: base)
            let roundTrip = WebDAVCloudProvider.serverRelativePath(from: url.path)
            XCTAssertEqual(roundTrip, fileId, "Round-trip failed for \(fileId): url=\(url.absoluteString)")
        }
    }

    func testDecodedFileAndFolderNamesPreserveLiteralPercentSequences() throws {
        let base = try XCTUnwrap(URL(string: "https://host.example.com/dav/"))

        XCTAssertEqual(
            WebDAVCloudProvider.url(forFileId: "/a%41b/vault%20name.kdbx", base: base).absoluteString,
            "https://host.example.com/dav/a%2541b/vault%2520name.kdbx"
        )
        XCTAssertEqual(
            WebDAVCloudProvider.url(forFolderPath: "/a%41b", base: base).absoluteString,
            "https://host.example.com/dav/a%2541b/"
        )
        XCTAssertEqual(WebDAVCloudProvider.serverRelativePath(from: "/a%41b/vault%20name.kdbx"), "/a%41b/vault%20name.kdbx")
    }

    func testFileURLResolutionWithPercentEncodedBasePath() throws {
        // mailbox.org (Open-Xchange) layout: the drive root folder is literally
        // named "Meine Dateien", so the normalized base URL carries a
        // percent-encoded space. Building the file URL from the *decoded* base
        // path used to hit the `percentEncodedPath` setter's fatalError — a
        // hard crash on every unlock of a database under such a base.
        let base = try WebDAVURL.normalizedBaseURL(
            from: "https://dav.mailbox.org/servlet/webdav.infostore/Meine Dateien"
        )
        XCTAssertEqual(base.absoluteString, "https://dav.mailbox.org/servlet/webdav.infostore/Meine%20Dateien/")

        let fileURL = WebDAVCloudProvider.url(forFileId: "/Tresor/Passwörter 2026.kdbx", base: base)
        XCTAssertEqual(
            fileURL.absoluteString,
            "https://dav.mailbox.org/servlet/webdav.infostore/Meine%20Dateien/Tresor/Passw%C3%B6rter%202026.kdbx"
        )

        let folderURL = WebDAVCloudProvider.url(forFolderPath: "/Tresor", base: base)
        XCTAssertEqual(
            folderURL.absoluteString,
            "https://dav.mailbox.org/servlet/webdav.infostore/Meine%20Dateien/Tresor/"
        )
    }

    func testFolderPathURLResolution() throws {
        let base = try XCTUnwrap(URL(string: "https://host.example.com/dav/"))

        XCTAssertEqual(WebDAVCloudProvider.url(forFolderPath: nil, base: base), base)
        XCTAssertEqual(WebDAVCloudProvider.url(forFolderPath: "/", base: base), base)

        let sub = WebDAVCloudProvider.url(forFolderPath: "/Vaults", base: base)
        XCTAssertTrue(sub.absoluteString.hasSuffix("/Vaults/"), "Subfolder should get a trailing slash: \(sub.absoluteString)")
    }

    // MARK: - rev semantics

    func testRevPrecedence() {
        let strong = makeResponse(eTag: "\"strong\"", ocETag: "\"oc\"", lastModified: "Tue, 01 Jul 2025 10:20:30 GMT")
        XCTAssertEqual(WebDAVCloudProvider.rev(from: strong), "\"strong\"")

        let oc = makeResponse(eTag: nil, ocETag: "\"oc-value\"", lastModified: "Tue, 01 Jul 2025 10:20:30 GMT")
        XCTAssertEqual(WebDAVCloudProvider.rev(from: oc), "lastmod:Tue, 01 Jul 2025 10:20:30 GMT")

        let lastmod = makeResponse(eTag: nil, ocETag: nil, lastModified: "Tue, 01 Jul 2025 10:20:30 GMT")
        XCTAssertEqual(WebDAVCloudProvider.rev(from: lastmod), "lastmod:Tue, 01 Jul 2025 10:20:30 GMT")

        let none = makeResponse(eTag: nil, ocETag: nil, lastModified: nil)
        XCTAssertNil(WebDAVCloudProvider.rev(from: none))
    }

    func testStrongIfMatchValue() {
        XCTAssertEqual(WebDAVCloudProvider.strongIfMatchValue(from: "\"strong\""), "\"strong\"")
        XCTAssertNil(WebDAVCloudProvider.strongIfMatchValue(from: "W/\"weak\""))
        XCTAssertNil(WebDAVCloudProvider.strongIfMatchValue(from: "lastmod:Tue, 01 Jul 2025 10:20:30 GMT"))
        XCTAssertNil(WebDAVCloudProvider.strongIfMatchValue(from: nil))
        XCTAssertNil(WebDAVCloudProvider.strongIfMatchValue(from: ""))
    }

    func testOnlySingleStrongETagsIdentifyContentAndAuthorizeConditionalWrites() {
        let provider = WebDAVCloudProvider()
        for tag in ["\"\"", "\"a,b\"", "\"strong\""] {
            XCTAssertTrue(provider.revisionIdentifiesContent(tag))
            XCTAssertEqual(provider.writeGuarantee(expectedRev: tag, byteCount: 1), .serverConditional)
        }
        for tag in ["", "*", "bare", "\"a\", \"b\"", "\"a b\"", "\"a\u{7f}\"", "W/bad", "w/\"tag\""] {
            XCTAssertFalse(provider.revisionIdentifiesContent(tag))
            XCTAssertNil(WebDAVCloudProvider.strongIfMatchValue(from: tag))
            XCTAssertNil(WebDAVCloudProvider.rev(eTag: tag, lastModified: nil))
            XCTAssertEqual(provider.writeGuarantee(expectedRev: tag, byteCount: 1), .preflightOnly)
        }
        for tag in [nil, "W/\"weak\"", "lastmod:Tue, 01 Jul 2025 10:20:30 GMT"] {
            XCTAssertFalse(provider.revisionIdentifiesContent(tag))
            XCTAssertEqual(provider.writeGuarantee(expectedRev: tag, byteCount: 1), .preflightOnly)
        }
        XCTAssertNil(WebDAVCloudProvider.rev(eTag: "lastmod:fake", lastModified: nil))
    }

    // MARK: - Provider: getMetadata

    func testGetMetadataUsesDepthZeroPropfind() async throws {
        let accountId = try seedCredential(username: "alice")
        let multistatus = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/vault.kdbx</d:href>
            <d:propstat>
              <d:prop>
                <d:resourcetype/>
                <d:getcontentlength>2048</d:getcontentlength>
                <d:getetag>"meta-etag"</d:getetag>
                <d:getlastmodified>Tue, 01 Jul 2025 10:20:30 GMT</d:getlastmodified>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """
        let responder = TransportResponder { request in
            XCTAssertEqual(request.httpMethod, "PROPFIND")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Depth"), "0")
            return StubResponse(status: 207, headers: [:], body: Data(multistatus.utf8))
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        let metadata = try await provider.getMetadata(accountId: accountId, fileId: "/vault.kdbx")

        XCTAssertEqual(metadata.rev, "\"meta-etag\"")
        XCTAssertNil(metadata.contentHash)
        XCTAssertEqual(metadata.size, 2048)
    }

    func testGetMetadataRejectsEmptyPropfindResponse() async throws {
        let accountId = try seedCredential(username: "alice")
        let multistatus = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:"/>
        """
        let responder = TransportResponder { request in
            XCTAssertEqual(request.httpMethod, "PROPFIND")
            return StubResponse(status: 207, headers: [:], body: Data(multistatus.utf8))
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        do {
            _ = try await provider.getMetadata(accountId: accountId, fileId: "/vault.kdbx")
            XCTFail("Expected file-not-found for an empty metadata response")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .fileNotFound)
        }
    }

    // MARK: - Provider: upload

    func testUploadSendsIfMatchForStrongRev() async throws {
        let accountId = try seedCredential(username: "alice")
        let recorder = MethodRecorder()
        let responder = TransportResponder { request in
            await recorder.record(request)
            return StubResponse(status: 204, headers: ["ETag": "\"new-etag\""])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        let metadata = try await provider.upload(
            accountId: accountId,
            fileId: "/vault.kdbx",
            data: Data("bytes".utf8),
            expectedRev: "\"strong-old\"",
            progress: { _ in }
        )

        let capturedPut = await recorder.firstMatching(method: "PUT")
        let put = try XCTUnwrap(capturedPut)
        XCTAssertEqual(put.value(forHTTPHeaderField: "If-Match"), "\"strong-old\"")
        XCTAssertEqual(metadata.rev, "\"new-etag\"")
    }

    /// WsgiDAV sends `getetag` unquoted, and a server may send it empty.
    @MainActor
    func testMalformedETagUploadsWithoutIfMatchOnlyAfterTheRemoteBytesMatch() async throws {
        addTeardownBlock { DatabaseListStore.clearAll() }
        // The last two are revisions an earlier build may have recorded or queued.
        let cases: [(getETag: String, recorded: String?, remoteEdited: Bool)] = [
            ("123-456-5", nil, false), ("", nil, false), ("&quot;a&quot;, &quot;b&quot;", nil, false),
            ("123-456-5", nil, true), ("", nil, true),
            ("123-456-5", "123-456-5", false), ("123-456-5", "123-456-5", true),
            ("123-456-5", "invalid-etag", false), ("123-456-5", "invalid-etag", true),
        ]
        for (getETag, recorded, remoteEdited) in cases {
            DatabaseListStore.clearAll()
            let label = "\(getETag) recorded as \(recorded ?? "nil"), edited: \(remoteEdited)"
            let base = Data("base-ciphertext".utf8)
            let server = MalformedETagServer(getETag: getETag, bytes: remoteEdited ? Data("other client".utf8) : base)
            let provider = server.provider()
            var reference = try DatabaseListStore.addCloud(provider: provider.id, accountId: "alice",
                file: .init(id: "/vault.kdbx", name: "vault.kdbx", path: "/vault.kdbx", isFolder: false, modifiedDate: nil, size: nil))
            reference.updateCloudSyncMetadata { $0.remoteRev = recorded }
            DatabaseListStore.testUpsert(reference)
            let context = try CloudJournalTestContext(reference: reference, base: base)

            let result = try await CloudDatabaseSaver.deliver(context.stored, reference: reference,
                environment: server.saverEnvironment(context.environment(), provider: provider))

            XCTAssertEqual(server.requests("GET").count, 1, label)
            if remoteEdited {
                guard case .conflict? = result else { XCTFail("Expected a conflict: \(label)"); continue }
                XCTAssertTrue(server.requests("PUT").isEmpty, label)
                XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(context.stored), context.payload, label)
            } else {
                guard case .saved(let updated)? = result else { XCTFail("Expected a save: \(label)"); continue }
                let puts = server.requests("PUT")
                XCTAssertEqual(puts.count, 1, label)
                XCTAssertNil(puts.first?.value(forHTTPHeaderField: "If-Match"), label)
                XCTAssertEqual(server.bytes, context.payload, label)
                XCTAssertEqual(updated.cloudSyncMetadata?.remoteRev, "\"after-put\"", label)
                XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty, label)
            }
        }
    }

    func testUploadNeverSendsAMalformedIfMatch() async throws {
        for revision in ["123-456-5", "\"A\", \"B\"", "", "*", "invalid-etag"] {
            let server = MalformedETagServer(getETag: "", bytes: Data())
            _ = try await server.provider().upload(accountId: "alice", fileId: "/vault.kdbx", data: Data("bytes".utf8),
                expectedRev: revision, progress: { _ in })
            let put = try XCTUnwrap(server.requests("PUT").first)
            XCTAssertNil(put.value(forHTTPHeaderField: "If-Match"), revision)
        }
    }

    func testUploadAndCreationIgnoreOCETagAndDoNotFetchALaterRevision() async throws {
        let credential = WebDAVCredential(serverURL: "https://host.example.com/dav/", username: "alice", password: "test")
        let recorder = MethodRecorder()
        let responder = TransportResponder { request in
            await recorder.record(request)
            if request.httpMethod == "PROPFIND" { return StubResponse(status: 404, headers: [:]) }
            return StubResponse(status: 201, headers: ["OC-ETag": "\"oc-only\""])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport), credentialLoader: { _ in credential })
        let upload = try await provider.upload(accountId: "alice", fileId: "/vault.kdbx", data: Data([1]),
            expectedRev: "W/\"weak\"", progress: { _ in })
        let created = try await provider.createFile(accountId: "alice", path: "/new.kdbx", data: Data([2]), progress: { _ in })
        XCTAssertNil(upload.rev)
        XCTAssertNil(created.metadata.rev)
        let put = await recorder.firstMatching(method: "PUT")
        XCTAssertNil(try XCTUnwrap(put).value(forHTTPHeaderField: "If-Match"))
        let head = await recorder.firstMatching(method: "HEAD")
        XCTAssertNil(head)
    }

    func testUploadOmitsIfMatchForLastmodRev() async throws {
        let accountId = try seedCredential(username: "alice")
        let recorder = MethodRecorder()
        let responder = TransportResponder { request in
            await recorder.record(request)
            return StubResponse(status: 204, headers: ["ETag": "\"new-etag\""])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        _ = try await provider.upload(
            accountId: accountId,
            fileId: "/vault.kdbx",
            data: Data("bytes".utf8),
            expectedRev: "lastmod:Tue, 01 Jul 2025 10:20:30 GMT",
            progress: { _ in }
        )

        let capturedPut = await recorder.firstMatching(method: "PUT")
        let put = try XCTUnwrap(capturedPut)
        XCTAssertNil(put.value(forHTTPHeaderField: "If-Match"))
    }

    @MainActor
    func testJournalRetainsWebDAVResponsesThatMayFollowAnUnobservedRetry() async throws {
        for status in [401, 403, 412, 423, 507, 503] {
            DatabaseListStore.clearAll()
            defer { DatabaseListStore.clearAll() }
            let accountId = "journal-\(status)"
            let credential = WebDAVCredential(serverURL: "https://host.example.com/dav/", username: accountId, password: "test")
            let puts = CloudJournalEffectCounter()
            let hiddenCommits = WebDAVCommitRecorder()
            let responder = TransportResponder { request in
                if request.httpMethod == "PUT" {
                    puts.record()
                    if status == 412 { hiddenCommits.record(request.httpBody ?? Data()) }
                    return StubResponse(status: puts.value == 1 ? status : 201, headers: ["ETag": "\"next\""])
                }
                return StubResponse(status: 200, headers: ["ETag": "\"base\""])
            }
            let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport), credentialLoader: { _ in credential })
            let reference = try! DatabaseListStore.addCloud(provider: provider.id, accountId: accountId,
                file: .init(id: "/journal.kdbx", name: "journal.kdbx", path: "/journal.kdbx", isFolder: false, modifiedDate: nil, size: nil))
            let context = try CloudJournalTestContext(reference: reference)
            var environment = context.environment(transport: CloudJournalTransport(revision: "\"base\""))
            environment.upload = { _, bytes, rev, progress in
                try await provider.upload(accountId: accountId, fileId: "/journal.kdbx", data: bytes, expectedRev: rev, progress: progress)
            }
            do {
                _ = try await CloudDatabaseSaver.deliver(context.stored, reference: reference, environment: environment)
                XCTFail("Expected HTTP failure")
            } catch {
                if status == 412 { XCTAssertEqual((error as? CloudUploadFailure)?.outcome, .uncertain) }
                else { XCTAssertNil(error as? CloudUploadFailure) }
            }
            let owner = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
            XCTAssertEqual(CloudJournalDecision.state(of: owner.marker), .unresolved, "No status after dispatch proves the PUT did not commit")
            XCTAssertTrue(owner.marker.isConflicted)
            XCTAssertFalse(owner.marker.attemptIsFenced == true)
            XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(owner), context.payload)
            XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
            XCTAssertEqual(puts.value, 1)
            if status == 412 { XCTAssertEqual(hiddenCommits.bytes, context.payload) }
            for _ in 0..<2 {
                guard case .conflict? = try await CloudDatabaseSaver.deliver(owner, reference: reference, environment: environment) else {
                    return XCTFail("Unknown PUT remains owned and is never resent")
                }
            }
            XCTAssertEqual(puts.value, 1)
            XCTAssertFalse(CloudJournalDecision.permitsMutation([owner.marker], changingKey: true))
            XCTAssertFalse(DatabaseListStore.remove(id: reference.id))
        }
    }

    func testUpload412ThrowsConflict() async throws {
        let accountId = try seedCredential(username: "alice")
        let responder = TransportResponder { request in
            if request.httpMethod == "PUT" {
                return StubResponse(status: 412, headers: [:])
            }
            // Fresh HEAD after the conflict.
            return StubResponse(status: 200, headers: ["ETag": "\"remote-fresh\""])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        do {
            _ = try await provider.upload(
                accountId: accountId,
                fileId: "/vault.kdbx",
                data: Data(),
                expectedRev: "\"strong-old\"",
                progress: { _ in }
            )
            XCTFail("Expected conflict")
        } catch let failure as CloudUploadFailure {
            XCTAssertEqual(failure.outcome, .uncertain)
            let error = failure.underlying
            guard case .conflict(let remoteRev) = error else {
                return XCTFail("Expected .conflict, got \(error)")
            }
            XCTAssertEqual(remoteRev, "\"remote-fresh\"")
        }
    }

    @MainActor
    func testSaveConflictsWhenAnotherClientEditsAfterAnUnidentifiedWebDAVPut() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        let credential = WebDAVCredential(serverURL: "https://host.example.com/dav/", username: "alice", password: "fixture")
        let accountId = "journal-post-commit"
        let fileId = "/journal.kdbx"
        let originalRev = "\"base\""
        let concurrentRev = "\"concurrent\""
        let concurrentBytes = Data("other client's ciphertext".utf8)
        let puts = CloudJournalEffectCounter()
        let heads = CloudJournalEffectCounter()
        let downloads = CloudJournalEffectCounter()
        let uploaded = WebDAVCommitRecorder()
        let responder = TransportResponder { request in
            if request.httpMethod == "PUT" {
                puts.record()
                uploaded.record(request.httpBody ?? Data())
                return StubResponse(status: 204, headers: [:])
            }
            heads.record()
            return StubResponse(status: 200, headers: ["ETag": concurrentRev])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport), credentialLoader: { _ in credential })
        var reference = try DatabaseListStore.addCloud(provider: provider.id, accountId: accountId,
            file: .init(id: fileId, name: "journal.kdbx", path: fileId, isFolder: false, modifiedDate: nil, size: nil))
        reference.updateCloudSyncMetadata { $0.remoteRev = originalRev }
        DatabaseListStore.testUpsert(reference)
        let first = try CloudJournalTestContext(reference: reference)
        var environment = first.environment()
        environment.revisionIdentifiesContent = { _, revision in provider.revisionIdentifiesContent(revision) }
        environment.getMetadata = { _ in
            CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: 0, rev: puts.value == 0 ? originalRev : concurrentRev)
        }
        environment.downloadRemoteData = { _ in
            downloads.record()
            return concurrentBytes
        }
        environment.upload = { _, bytes, revision, progress in
            try await provider.upload(accountId: accountId, fileId: fileId, data: bytes, expectedRev: revision, progress: progress)
        }

        guard case .saved(let updated)? = try await CloudDatabaseSaver.deliver(first.stored,
            reference: reference, environment: environment) else { return XCTFail("Expected first save to be confirmed") }
        XCTAssertNil(updated.cloudSyncMetadata?.remoteRev)
        XCTAssertEqual(uploaded.bytes, first.payload)
        XCTAssertEqual(heads.value, 0)
        XCTAssertEqual(downloads.value, 0)

        let second = try CloudJournalTestContext(reference: updated, base: first.payload, payload: Data("second local edit".utf8))
        guard case .conflict(let revision)? = try await CloudDatabaseSaver.deliver(second.stored,
            reference: updated, environment: environment) else { return XCTFail("The concurrent edit must block the second upload") }
        XCTAssertEqual(revision, concurrentRev)
        XCTAssertEqual(downloads.value, 1)
        XCTAssertEqual(puts.value, 1)
        XCTAssertEqual(uploaded.bytes, first.payload)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(second.stored), second.payload)
    }

    // MARK: - Provider: createFile

    func testCreateFileSendsIfNoneMatchStar() async throws {
        let accountId = try seedCredential(username: "alice")
        let recorder = MethodRecorder()
        let responder = TransportResponder { request in
            await recorder.record(request)
            if request.httpMethod == "PROPFIND" { return StubResponse(status: 404, headers: [:]) }
            return StubResponse(status: 201, headers: ["ETag": "\"created-etag\""])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        let created = try await provider.createFile(
            accountId: accountId,
            path: "/Vaults/new%20db 100%.kdbx",
            data: Data("bytes".utf8),
            progress: { _ in }
        )

        let capturedPut = await recorder.firstMatching(method: "PUT")
        let put = try XCTUnwrap(capturedPut)
        XCTAssertEqual(put.value(forHTTPHeaderField: "If-None-Match"), "*")
        XCTAssertEqual(put.url?.absoluteString, "https://host.example.com/dav/Vaults/new%2520db%20100%25.kdbx")
        XCTAssertEqual(created.file.id, "/Vaults/new%20db 100%.kdbx")
        XCTAssertEqual(created.metadata.rev, "\"created-etag\"")
        XCTAssertEqual(created.file.name, "new%20db 100%.kdbx")
        XCTAssertEqual(created.file.path, "/Vaults/new%20db 100%.kdbx")
    }

    func testCreateFileProvesAnExistingNameWithoutSendingAPut() async throws {
        let accountId = try seedCredential(username: "alice")
        let recorder = MethodRecorder()
        let existing = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/Vaults/taken.kdbx</d:href>
            <d:propstat>
              <d:prop><d:resourcetype/><d:getcontentlength>9</d:getcontentlength></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """
        let responder = TransportResponder { request in
            await recorder.record(request)
            if request.httpMethod == "PROPFIND" { return StubResponse(status: 207, headers: [:], body: Data(existing.utf8)) }
            return StubResponse(status: 201, headers: [:])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        do {
            _ = try await provider.createFile(accountId: accountId, path: "/Vaults/taken.kdbx", data: Data([1]), progress: { _ in })
            XCTFail("Expected a proven conflict")
        } catch let failure as CloudUploadFailure {
            XCTAssertEqual(failure.outcome, .rejected)
            XCTAssertEqual(failure.underlying, .conflict(remoteRev: nil))
        }
        let put = await recorder.firstMatching(method: "PUT")
        XCTAssertNil(put)
    }

    func testCreateFile412AfterAnAbsentProbeStaysUnproven() async throws {
        let accountId = try seedCredential(username: "alice")
        let responder = TransportResponder { request in
            StubResponse(status: request.httpMethod == "PROPFIND" ? 404 : 412, headers: [:])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        do {
            _ = try await provider.createFile(accountId: accountId, path: "/Vaults/new.kdbx", data: Data([1]), progress: { _ in })
            XCTFail("Expected conflict")
        } catch {
            XCTAssertNil(error as? CloudUploadFailure, "A 412 can answer an invisible resend of our own PUT")
            guard case .conflict? = error as? CloudProviderError else { return XCTFail("Expected .conflict, got \(error)") }
        }
    }

    // MARK: - Provider: listFiles

    func testListFilesFiltersSortsAndAppliesQuery() async throws {
        let accountId = try seedCredential(username: "alice")
        let multistatus = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/</d:href>
            <d:propstat>
              <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/zeta.kdbx</d:href>
            <d:propstat>
              <d:prop><d:resourcetype/></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/alpha.kdbx</d:href>
            <d:propstat>
              <d:prop><d:resourcetype/></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/notes.txt</d:href>
            <d:propstat>
              <d:prop><d:resourcetype/></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/Backups/</d:href>
            <d:propstat>
              <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """
        let responder = TransportResponder { _ in
            StubResponse(status: 207, headers: [:], body: Data(multistatus.utf8))
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        // No query: folders first (case-insensitive), .txt filtered out.
        let all = try await provider.listFiles(accountId: accountId, path: nil, query: nil, includesAllFiles: false)
        XCTAssertEqual(all.map(\.name), ["Backups", "alpha.kdbx", "zeta.kdbx"])
        XCTAssertFalse(all.contains(where: { $0.name == "notes.txt" }))

        // Query: filters by name substring.
        let filtered = try await provider.listFiles(accountId: accountId, path: nil, query: "alpha", includesAllFiles: false)
        XCTAssertEqual(filtered.map(\.name), ["alpha.kdbx"])
    }

    func testListFilesShowsDatabasesStoredWithoutTheKDBXExtensionOnlyWhenAllFilesAreRequested() async throws {
        let accountId = try seedCredential(username: "alice")
        let multistatus = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/</d:href>
            <d:propstat>
              <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/vault.bin</d:href>
            <d:propstat>
              <d:prop><d:resourcetype/></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/personal.kdbx</d:href>
            <d:propstat>
              <d:prop><d:resourcetype/></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/Archive/</d:href>
            <d:propstat>
              <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """
        let responder = TransportResponder { _ in
            StubResponse(status: 207, headers: [:], body: Data(multistatus.utf8))
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        let databasesOnly = try await provider.listFiles(accountId: accountId, path: nil, query: nil, includesAllFiles: false)
        XCTAssertEqual(databasesOnly.map(\.name), ["Archive", "personal.kdbx"])

        let allFiles = try await provider.listFiles(accountId: accountId, path: nil, query: nil, includesAllFiles: true)
        XCTAssertEqual(allFiles.map(\.name), ["Archive", "personal.kdbx", "vault.bin"])
        XCTAssertEqual(allFiles.last?.id, "/vault.bin")

        let searched = try await provider.listFiles(accountId: accountId, path: nil, query: "vault", includesAllFiles: true)
        XCTAssertEqual(searched.map(\.name), ["vault.bin"])
    }

    // MARK: - Provider: not authenticated

    func testGetMetadataThrowsNotAuthenticatedWithoutCredential() async {
        let responder = TransportResponder { _ in
            StubResponse(status: 200, headers: [:])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))

        do {
            _ = try await provider.getMetadata(accountId: "webdav-nonexistent", fileId: "/vault.kdbx")
            XCTFail("Expected notAuthenticated")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .notAuthenticated)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - connect()

    func testConnectProbesDepth0StoresCredentialAndAccount() async throws {
        try skipIfKeychainUnavailable()
        let recorder = MethodRecorder()
        let responder = TransportResponder { request in
            await recorder.record(request)
            return StubResponse(status: 207, headers: [:], body: Data(Self.emptyMultistatus.utf8))
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))
        let config = WebDAVConnectionConfiguration(
            serverURL: "https://cloud.example.com/dav",
            username: "alice",
            password: "s3cr3t"
        )

        let account = try await provider.connect(config)
        seededAccountIds.append(account.id)

        // Probe was a PROPFIND Depth 0.
        let capturedProbe = await recorder.firstMatching(method: "PROPFIND")
        let probe = try XCTUnwrap(capturedProbe)
        XCTAssertEqual(probe.value(forHTTPHeaderField: "Depth"), "0")

        // Credential persisted + account upserted.
        XCTAssertTrue(account.id.hasPrefix("webdav-"))
        XCTAssertNotNil(CloudTokenStore.tokenData(provider: providerId, accountId: account.id))
        XCTAssertNotNil(CloudAccountStore.account(provider: providerId, accountId: account.id))
        XCTAssertEqual(account.displayName, "alice@cloud.example.com/dav")
    }

    func testConnect401ThrowsNotAuthenticatedAndPersistsNothing() async throws {
        let responder = TransportResponder { _ in
            StubResponse(status: 401, headers: [:])
        }
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport))
        let base = try WebDAVURL.normalizedBaseURL(from: "https://cloud.example.com/dav")
        let expectedAccountId = WebDAVURL.accountId(normalizedBaseURL: base, username: "alice")
        let config = WebDAVConnectionConfiguration(
            serverURL: "https://cloud.example.com/dav",
            username: "alice",
            password: "wrong"
        )

        do {
            _ = try await provider.connect(config)
            XCTFail("Expected notAuthenticated")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .notAuthenticated)
        }

        XCTAssertNil(CloudTokenStore.tokenData(provider: providerId, accountId: expectedAccountId))
        XCTAssertNil(CloudAccountStore.account(provider: providerId, accountId: expectedAccountId))
    }

    // MARK: - Helpers

    private static let emptyMultistatus = """
    <?xml version="1.0"?>
    <d:multistatus xmlns:d="DAV:">
      <d:response>
        <d:href>/dav/</d:href>
        <d:propstat>
          <d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """

    private func makeResponse(eTag: String?, ocETag: String?, lastModified: String?) -> WebDAVClient.Response {
        WebDAVClient.Response(
            statusCode: 200,
            data: Data(),
            eTag: eTag,
            ocETag: ocETag,
            lastModified: lastModified,
            contentLength: nil
        )
    }

    /// Seeds a `WebDAVCredential` for a base URL + username into `CloudTokenStore`
    /// and returns the derived accountId (tracked for cleanup). Skips the test if
    /// Keychain writes are unavailable in the host.
    private func seedCredential(
        baseURL: String = "https://host.example.com/dav/",
        username: String
    ) throws -> String {
        let normalized = try WebDAVURL.normalizedBaseURL(from: baseURL)
        let accountId = WebDAVURL.accountId(normalizedBaseURL: normalized, username: username)
        let credential = WebDAVCredential(
            serverURL: normalized.absoluteString,
            username: username,
            password: "s3cr3t"
        )
        let payload = try JSONEncoder().encode(credential)
        guard CloudTokenStore.setTokenData(payload, provider: providerId, accountId: accountId) else {
            throw XCTSkip("Keychain writes are unavailable in the current test host.")
        }
        seededAccountIds.append(accountId)
        return accountId
    }

    private func skipIfKeychainUnavailable() throws {
        let probeId = "webdav-keychain-probe"
        guard CloudTokenStore.setTokenData(Data("x".utf8), provider: providerId, accountId: probeId) else {
            throw XCTSkip("Keychain writes are unavailable in the current test host.")
        }
        _ = CloudTokenStore.deleteToken(provider: providerId, accountId: probeId)
    }
}

// MARK: - Stub transport plumbing

private struct StubResponse {
    let status: Int
    let headers: [String: String]
    var body: Data = Data()
}

/// Wraps an async responder closure into a `WebDAVClient.Transport`, building the
/// `HTTPURLResponse` from the returned `StubResponse`.
private final class WebDAVCommitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()
    var bytes: Data { lock.withLock { value } }
    func record(_ data: Data) { lock.withLock { value = data } }
}

private struct TransportResponder {
    let respond: @Sendable (URLRequest) async -> StubResponse

    init(_ respond: @escaping @Sendable (URLRequest) async -> StubResponse) {
        self.respond = respond
    }

    var transport: WebDAVClient.Transport {
        { request in
            let stub = await respond(request)
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.com/")!,
                statusCode: stub.status,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )!
            return (stub.body, response)
        }
    }
}

/// Records requests so tests can assert which HTTP methods/headers were sent.
private actor MethodRecorder {
    private(set) var requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        requests.append(request)
    }

    func firstMatching(method: String) -> URLRequest? {
        requests.first { $0.httpMethod == method }
    }
}

/// One stored file behind a server whose PROPFIND `getetag` is malformed but whose PUT answers a valid ETag.
private final class MalformedETagServer: @unchecked Sendable {
    private let lock = NSLock()
    private let getETag: String
    private var stored: Data
    private var received: [URLRequest] = []

    init(getETag: String, bytes: Data) {
        self.getETag = getETag
        stored = bytes
    }

    var bytes: Data { lock.withLock { stored } }
    func requests(_ method: String) -> [URLRequest] { lock.withLock { received.filter { $0.httpMethod == method } } }

    func provider() -> WebDAVCloudProvider {
        let responder = TransportResponder { request in self.respond(to: request) }
        return WebDAVCloudProvider(client: WebDAVClient(transport: responder.transport), credentialLoader: { _ in
            WebDAVCredential(serverURL: "https://host.example.com/dav/", username: "alice", password: "test")
        })
    }

    func saverEnvironment(_ base: CloudDatabaseSaver.Environment, provider: WebDAVCloudProvider) -> CloudDatabaseSaver.Environment {
        var environment = base
        environment.getMetadata = { _ in try await provider.getMetadata(accountId: "alice", fileId: "/vault.kdbx") }
        environment.downloadRemoteData = { reference in
            guard let metadata = reference.cloudSyncMetadata else { throw SaveError.saveContextUnavailable }
            return try await CloudDatabaseSaver.downloadRemoteSnapshot(provider: provider, metadata: metadata).data
        }
        environment.upload = { _, bytes, revision, progress in
            try await provider.upload(accountId: "alice", fileId: "/vault.kdbx", data: bytes, expectedRev: revision, progress: progress)
        }
        environment.revisionIdentifiesContent = { _, revision in provider.revisionIdentifiesContent(revision) }
        environment.writeGuarantee = { _, revision, count in provider.writeGuarantee(expectedRev: revision, byteCount: count) }
        return environment
    }

    private func respond(to request: URLRequest) -> StubResponse {
        lock.withLock {
            received.append(request)
            switch request.httpMethod {
            case "PROPFIND":
                let xml = """
                <d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/vault.kdbx</d:href><d:propstat><d:prop>
                <d:getcontentlength>\(stored.count)</d:getcontentlength><d:getetag>\(getETag)</d:getetag></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """
                return StubResponse(status: 207, headers: [:], body: Data(xml.utf8))
            case "PUT":
                stored = request.httpBody ?? Data()
                return StubResponse(status: 204, headers: ["ETag": "\"after-put\""])
            default:
                return StubResponse(status: 200, headers: [:], body: stored)
            }
        }
    }
}
