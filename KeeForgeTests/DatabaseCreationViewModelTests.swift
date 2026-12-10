import XCTest
import RemoteFileTransports
@testable import KeeForge

/// Covers `DatabaseCreationViewModel`'s own state/lifecycle logic. Scenarios
/// belonging to `DatabaseCreationService` itself (filename sanitation, KDF
/// defaults, cloud upload/duplicate handling, etc.) live in
/// `DatabaseCreationServiceTests.swift` and are intentionally not repeated
/// here.
///
/// The view model threads a constructor-injected
/// `DatabaseCreationService.Environment` (default `.live`) into every service
/// call. Most tests use the default and exercise the real (network-free)
/// local creation/preparation path; the cloud-creation tests inject a fake
/// `createCloudFile` to reach the upload success/failure branches — including
/// `cloudCreationMessage(for:)`'s `.conflict` formatting — deterministically.
@MainActor
final class DatabaseCreationViewModelTests: XCTestCase {
    private var creationJournalRoot: URL!

    private func isolatedCreationQueue() -> PendingUploadQueue.Environment {
        let root = creationJournalRoot!
        var queue = PendingUploadQueue.Environment.live
        queue.appGroupContainerURL = { root }
        queue.createDirectory = { try createDurableDirectory(at: $0, anchor: root) }
        queue.postDarwinNotification = {}
        return queue
    }

    override func setUp() async throws {
        try await super.setUp()
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        creationJournalRoot = AppGroupContainer.url.appendingPathComponent("creation-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: creationJournalRoot, withIntermediateDirectories: true)
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
    }

    override func tearDown() async throws {
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
        if let creationJournalRoot { try? FileManager.default.removeItem(at: creationJournalRoot) }
        try await super.tearDown()
    }

    #if os(macOS)
    func testLocalPanelWritesEncryptedBytesAndRegistersUnlockedResult() async throws {
        let model = DatabaseCreationViewModel()
        model.databaseName = "Native"
        model.password = "creation password"
        model.confirmPassword = model.password
        let url = try makeTemporaryFileURL(name: "Native.kdbx", contents: Data())
        let created = await model.createLocal { name in
            XCTAssertEqual(name, "Native.kdbx")
            return url
        }
        let result = try XCTUnwrap(created)
        let bytes = try Data(contentsOf: url)
        let parsed = try KDBXParser.parseWithMeta(data: bytes, compositeKey: result.compositeKey, sessionKey: result.sessionKey)
        XCTAssertEqual(parsed.rootGroup.groups.first?.name, "Native")
        XCTAssertEqual(DatabaseListStore.databases.map(\.id), [result.reference.id])
        XCTAssertEqual(model.password, "")
        XCTAssertEqual(model.confirmPassword, "")
        XCTAssertNil(model.preparedDatabase)
    }

    func testCancelAndCloseDuringPanelClearSecretsAndDropLateURL() async throws {
        let model = DatabaseCreationViewModel()
        model.databaseName = "Cancelled"
        model.password = "secret"
        model.confirmPassword = model.password
        let url = try makeTemporaryFileURL(name: "cancelled.kdbx", contents: Data([42]))
        let result = await model.createLocal { _ in
            model.cancelPendingCreation()
            return url
        }
        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: url), Data([42]))
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
        XCTAssertEqual(model.password, "")
        XCTAssertEqual(model.confirmPassword, "")
    }

    func testClosedNativeCreationDropsLatePreparationBeforeWriting() async throws {
        let prepared = try await DatabaseCreationService.prepare(request: DatabasePreparationRequest(
            displayName: "Late", password: "secret", keyFileData: nil, keyFileBookmarkData: nil, keyFileFilename: nil))
        let suspension = CreationSuspension<PreparedDatabase>()
        let model = DatabaseCreationViewModel(preparationOperation: { _, _ in try await suspension.wait() })
        model.databaseName = "Late"
        model.password = "secret"
        model.confirmPassword = model.password
        let url = try makeTemporaryFileURL(name: "Late.kdbx", contents: Data([42]))
        let creation = Task { await model.createLocal { _ in url } }
        await suspension.waitUntilStarted()
        model.cancelPendingCreation()
        await suspension.resolve(.success(prepared))
        let result = await creation.value
        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: url), Data([42]))
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
        XCTAssertEqual(model.password, "")
        XCTAssertEqual(model.confirmPassword, "")
        XCTAssertNil(model.preparedDatabase)
    }

    func testFailedWriteKeepsFormAvailableForRetry() async throws {
        let model = DatabaseCreationViewModel()
        model.databaseName = "Retry"
        model.password = "secret"
        model.confirmPassword = model.password
        let url = try makeTemporaryFileURL(name: "Retry.kdbx", contents: Data())
        let failure = await model.createLocal { _ in url.appendingPathComponent("missing/file.kdbx") }
        XCTAssertNil(failure)
        XCTAssertNotNil(model.creationError)
        XCTAssertNil(model.preparedDatabase)
        XCTAssertEqual(model.password, "secret")
        let retry = await model.createLocal { _ in url }
        XCTAssertNotNil(retry)
        XCTAssertFalse(try Data(contentsOf: url).isEmpty)
        XCTAssertNil(model.preparedDatabase)
    }

    func testChoosingAListedDatabaseFileIsRefusedBeforeAnythingIsWritten() async throws {
        let url = try makeTemporaryFileURL(name: "Listed.kdbx", contents: Data([42]))
        let listed = try TestDatabaseSupport.makeReference(for: url)
        DatabaseListStore.testUpsert(listed)
        let preparations = PreparationCount()
        let model = DatabaseCreationViewModel(preparationOperation: { request, environment in
            await preparations.increment()
            return try await DatabaseCreationService.prepare(request: request, environment: environment)
        })
        model.databaseName = "Listed"
        model.password = "secret"
        model.confirmPassword = model.password
        let result = await model.createLocal { _ in url }
        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: url), Data([42]))
        let preparationCount = await preparations.value
        XCTAssertEqual(preparationCount, 0)
        XCTAssertEqual(DatabaseListStore.databases.map(\.id), [listed.id])
        XCTAssertEqual(model.creationError, DatabaseListStore.AddDatabaseError
            .duplicateFile(existingReferenceID: listed.id, filename: listed.displayName).localizedDescription)
        XCTAssertEqual(model.password, "secret")
    }

    func testSavePanelCancelKeepsFormAvailableForRetry() async {
        let model = DatabaseCreationViewModel()
        model.databaseName = "Retry"
        model.password = "secret"
        model.confirmPassword = model.password
        let result = await model.createLocal { _ in nil }
        XCTAssertNil(result)
        XCTAssertEqual(model.password, "secret")
        XCTAssertNil(model.preparedDatabase)
        XCTAssertTrue(model.validateForDestinationSelection())
    }
    #endif

    // MARK: - selectKeyFile / clearKeyFile

    #if os(macOS)
    func testSelectLockedKeyFileLoadsDataAndBookmark() throws {
        let url = try makeTemporaryFileURL(name: "locked.keyx", contents: Data("key-bytes".utf8))
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)

        let viewModel = DatabaseCreationViewModel()
        try viewModel.selectKeyFile(url: url)

        XCTAssertEqual(viewModel.keyFileData, Data("key-bytes".utf8))
        XCTAssertEqual(viewModel.keyFileFilename, "locked.keyx")
        let bookmark = try XCTUnwrap(viewModel.keyFileBookmarkData)
        XCTAssertNotNil(SecurityScopedBookmarkManager.resolveURL(from: bookmark))
    }
    #endif

    func testValidNameShowsFilenamePreviewWithoutReplacementExplanation() {
        let viewModel = DatabaseCreationViewModel()
        viewModel.databaseName = "Family Vault"

        XCTAssertEqual(viewModel.filenamePreview, "Family Vault.kdbx")
        XCTAssertFalse(viewModel.showsFilenameReplacementExplanation)
    }

    func testReplacedCharactersShowFilenamePreviewAndExplanation() {
        let viewModel = DatabaseCreationViewModel()
        for character in "/:\\?*|\"<>" {
            viewModel.databaseName = "Family\(character)Vault"

            XCTAssertEqual(viewModel.filenamePreview, "Family_Vault.kdbx")
            XCTAssertTrue(viewModel.showsFilenameReplacementExplanation)
        }
    }

    func testTrimmingAloneDoesNotShowReplacementExplanation() {
        let viewModel = DatabaseCreationViewModel()
        for name in ["  Family Vault  ", ".Family Vault.", " \n.Family Vault.\t "] {
            viewModel.databaseName = name

            XCTAssertEqual(viewModel.filenamePreview, "Family Vault.kdbx")
            XCTAssertFalse(viewModel.showsFilenameReplacementExplanation)
        }
    }

    func testPercentNamesShowLiteralPreviewWithoutReplacementExplanation() {
        let viewModel = DatabaseCreationViewModel()
        for name in ["100%", "new%20db 100%"] {
            viewModel.databaseName = name

            XCTAssertEqual(viewModel.filenamePreview, "\(name).kdbx")
            XCTAssertFalse(viewModel.showsFilenameReplacementExplanation)
        }
    }

    func testInvalidNameHasNoFilenamePreviewOrReplacementExplanation() {
        let viewModel = DatabaseCreationViewModel()
        for name in ["", "   ", " .\n. "] {
            viewModel.databaseName = name

            XCTAssertNil(viewModel.filenamePreview)
            XCTAssertFalse(viewModel.showsFilenameReplacementExplanation)
        }
    }

    func testSelectKeyFileLoadsDataBookmarkAndFilenameAndClearsDisplayedErrors() throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.validationError = "stale validation error"
        viewModel.creationError = "stale creation error"
        let keyFileURL = try makeTemporaryFileURL(name: "MyKey.keyx", contents: Data("key-bytes".utf8))

        try viewModel.selectKeyFile(url: keyFileURL)

        XCTAssertEqual(viewModel.keyFileData, Data("key-bytes".utf8))
        XCTAssertEqual(viewModel.keyFileFilename, "MyKey.keyx")
        XCTAssertNotNil(viewModel.keyFileBookmarkData)
        XCTAssertEqual(viewModel.keyFileSummary, "MyKey.keyx")
        XCTAssertNil(viewModel.validationError)
        XCTAssertNil(viewModel.creationError)
    }

    func testClearKeyFileResetsAllKeyFileStateAndDisplayedErrors() throws {
        let viewModel = DatabaseCreationViewModel()
        let keyFileURL = try makeTemporaryFileURL(name: "MyKey.keyx", contents: Data("key-bytes".utf8))
        try viewModel.selectKeyFile(url: keyFileURL)
        viewModel.validationError = "stale validation error"
        viewModel.creationError = "stale creation error"

        viewModel.clearKeyFile()

        XCTAssertNil(viewModel.keyFileData)
        XCTAssertNil(viewModel.keyFileBookmarkData)
        XCTAssertNil(viewModel.keyFileFilename)
        XCTAssertEqual(viewModel.keyFileSummary, "None")
        XCTAssertNil(viewModel.validationError)
        XCTAssertNil(viewModel.creationError)
    }

    // MARK: - Advanced cipher / KDF preset selection

    func testAdvancedSelectionDefaultsToAES256AndBalancedPreset() {
        let viewModel = DatabaseCreationViewModel()

        XCTAssertEqual(viewModel.cipher, .aes256)
        XCTAssertEqual(viewModel.kdfPreset, .balanced)
    }

    func testChosenCipherAndPresetThreadIntoPreparedDatabase() async throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.databaseName = "Tuned"
        viewModel.password = "tuned password"
        viewModel.confirmPassword = "tuned password"
        viewModel.cipher = .chacha20
        viewModel.kdfPreset = .strong

        let succeeded = await viewModel.prepareForExport()

        XCTAssertTrue(succeeded)
        let summary = try KDBXFileSummary.inspect(data: viewModel.preparedEncryptedBytes)
        XCTAssertEqual(summary.cipher, .chaCha20)
        XCTAssertEqual(
            summary.keyDerivation,
            .argon2id(
                iterations: 10,
                memoryBytes: 128 << 20,
                parallelism: DatabaseCreationDefaults.argon2idParallelism
            )
        )
    }

    // MARK: - prepareForExport / completeExport lifecycle

    func testPrepareForExportSucceedsClearsSecretsButKeepsKeyFileMetadata() async throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.databaseName = "new%20db 100%"
        viewModel.password = "correct horse battery staple"
        viewModel.confirmPassword = "correct horse battery staple"
        let keyFileURL = try makeTemporaryFileURL(name: "MyKey.keyx", contents: Data("key-bytes".utf8))
        try viewModel.selectKeyFile(url: keyFileURL)

        let succeeded = await viewModel.prepareForExport()

        XCTAssertTrue(succeeded)
        XCTAssertFalse(viewModel.isCreating)
        XCTAssertNil(viewModel.creationError)
        XCTAssertNil(viewModel.validationError)
        XCTAssertNotNil(viewModel.preparedDatabase)
        XCTAssertEqual(viewModel.suggestedFilename, "new%20db 100%.kdbx")
        XCTAssertEqual(viewModel.preparedFilename, "new%20db 100%.kdbx")
        XCTAssertFalse(viewModel.preparedEncryptedBytes.isEmpty)
        // clearSecrets() runs on success: password/confirmPassword/keyFileData
        // clear, but keyFileFilename/keyFileBookmarkData are untouched — they
        // are not secrets and completeExport still needs them via
        // preparedDatabase.
        XCTAssertEqual(viewModel.password, "")
        XCTAssertEqual(viewModel.confirmPassword, "")
        XCTAssertNil(viewModel.keyFileData)
        XCTAssertEqual(viewModel.keyFileFilename, "MyKey.keyx")
    }

    func testPrepareForExportFailsValidationAndSurfacesErrorWithoutPreparingADatabase() async throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.databaseName = "Personal"
        viewModel.password = "one"
        viewModel.confirmPassword = "two"

        let succeeded = await viewModel.prepareForExport()

        XCTAssertFalse(succeeded)
        XCTAssertNil(viewModel.preparedDatabase)
        XCTAssertEqual(viewModel.validationError, "Password confirmation does not match.")
        XCTAssertFalse(viewModel.isCreating)
    }

    func testPrepareForExportRejectsMissingNameSecretAndKeyFile() async throws {
        let viewModel = DatabaseCreationViewModel()
        // No databaseName, no password, no key file: fails DatabaseCreationService.normalizedFilename first.
        let succeeded = await viewModel.prepareForExport()

        XCTAssertFalse(succeeded)
        XCTAssertNil(viewModel.preparedDatabase)
        XCTAssertNotNil(viewModel.validationError)
    }

    func testCompleteExportRegistersLocalDatabaseAndClearsPreparedDatabase() async throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.databaseName = "Exported"
        viewModel.password = "export password"
        viewModel.confirmPassword = "export password"
        _ = await viewModel.prepareForExport()
        XCTAssertNotNil(viewModel.preparedDatabase)
        let prepared = try XCTUnwrap(viewModel.preparedDatabase)
        let destinationURL = try makeTemporaryFileURL(name: "Exported.kdbx", contents: Data())
        for foreignBytes in [Data(), Data("another exported file".utf8)] {
            try CoordinatedFileReader.writeData(foreignBytes, to: destinationURL, options: .atomicProtected)
            XCTAssertThrowsError(try viewModel.completeExport(to: destinationURL)) { error in
                XCTAssertEqual(error as? PendingLocalSaveStore.OwnershipError, .targetChanged)
            }
            XCTAssertEqual(viewModel.preparedDatabase?.encryptedBytes, prepared.encryptedBytes)
            XCTAssertTrue(DatabaseListStore.databases.isEmpty)
            XCTAssertEqual(try Data(contentsOf: destinationURL), foreignBytes)
        }
        let unregistered = try TestDatabaseSupport.makeReference(for: destinationURL, id: prepared.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: DatabaseListStore.cacheLocation(for: unregistered).path))
        try CoordinatedFileReader.writeData(prepared.encryptedBytes, to: destinationURL, options: .atomicProtected)

        let created = try viewModel.completeExport(to: destinationURL)

        XCTAssertEqual(created.reference.filename, "Exported.kdbx")
        XCTAssertEqual(try Data(contentsOf: destinationURL), prepared.encryptedBytes)
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: created.reference)), prepared.encryptedBytes)
        XCTAssertEqual(created.openTimeSHA512, FileDigest.sha512(prepared.encryptedBytes))
        XCTAssertNil(viewModel.preparedDatabase)
        XCTAssertEqual(DatabaseListStore.databases.map(\.id), [created.reference.id])
    }

    func testCompleteExportWithoutAPreparedDatabaseThrowsDestinationUnavailable() throws {
        let viewModel = DatabaseCreationViewModel()
        let destinationURL = try makeTemporaryFileURL(name: "Nothing.kdbx", contents: Data())

        XCTAssertThrowsError(try viewModel.completeExport(to: destinationURL)) { error in
            XCTAssertEqual(error as? DatabaseCreationService.CreationError, .destinationUnavailable)
        }
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
    }

    // MARK: - createInCloud error surfacing / cloudCreationMessage(for:) formatting

    func testCreateInCloudSurfacesGenericErrorMessageWhenProviderIsUnavailable() async throws {
        var environment = DatabaseCreationService.Environment.live
        environment.creationQueue = isolatedCreationQueue()
        let viewModel = DatabaseCreationViewModel(environment: environment)
        viewModel.databaseName = "Cloud Vault"
        viewModel.password = "cloud password"
        viewModel.confirmPassword = "cloud password"

        // "not-a-real-provider" is not a CloudProviderKind rawValue, so
        // CloudProviderRegistry.provider(for:) returns nil and the live
        // environment throws CloudProviderError.notAuthenticated
        // deterministically, with no network access — this keeps one test on
        // the default `.live` environment path the app actually runs.
        let created = await viewModel.createInCloud(provider: "not-a-real-provider", accountID: "acct-1", folderPath: nil)

        XCTAssertNil(created)
        XCTAssertFalse(viewModel.isCreating)
        XCTAssertEqual(viewModel.creationError, CloudProviderError.notAuthenticated.localizedDescription)
        let records = try PendingUploadQueue.listCreations(environment: environment.creationQueue)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.intent.phase, .prepared)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(FileDigest.sha512(try PendingUploadQueue.readCreationPayload(record, environment: environment.creationQueue)), record.intent.payloadSHA512)
    }

    func testCreateInCloudReportsAmbiguousConflictForRecovery() async throws {
        let viewModel = DatabaseCreationViewModel(
            environment: cloudEnvironment { _, _, _, _, _ in
                throw CloudProviderError.conflict(remoteRev: "rev-existing")
            }
        )
        viewModel.databaseName = "Cloud Vault"
        viewModel.password = "cloud password"
        viewModel.confirmPassword = "cloud password"

        let created = await viewModel.createInCloud(
            provider: CloudProviderKind.dropbox.rawValue,
            accountID: "acct-1",
            folderPath: nil
        )

        XCTAssertNil(created)
        XCTAssertFalse(viewModel.isCreating)
        XCTAssertEqual(
            viewModel.creationError,
            "Cloud creation may have succeeded. Open Cloud Recovery to keep or recover the encrypted copy."
        )
        // On failure secrets stay put so the user can retry without retyping.
        XCTAssertEqual(viewModel.password, "cloud password")
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
    }

    func testCreateInCloudShowsExistingNameWhenWebDAVProvesItAndFreesTheName() async throws {
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: { request in
            let exists = request.httpMethod == "PROPFIND"
            let body = exists ? Data("""
                <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>\(request.url?.path ?? "")</d:href>\
                <d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """.utf8) : Data()
            return (body, HTTPURLResponse(url: request.url!, statusCode: exists ? 207 : 201, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }), credentialLoader: { _ in WebDAVCredential(serverURL: "https://host.example.com/dav/", username: "u", password: "p") })
        let environment = cloudEnvironment { _, accountID, path, data, progress in
            try await provider.createFile(accountId: accountID, path: path, data: data, progress: progress)
        }
        for _ in 0..<2 {
            let viewModel = DatabaseCreationViewModel(environment: environment)
            viewModel.databaseName = "Taken"
            viewModel.password = "cloud password"
            viewModel.confirmPassword = "cloud password"

            let created = await viewModel.createInCloud(provider: CloudProviderKind.webDAV.rawValue, accountID: "acct-1", folderPath: nil)

            XCTAssertNil(created)
            XCTAssertEqual(viewModel.creationError, "A database with this name already exists in this cloud folder.")
            XCTAssertEqual(viewModel.password, "cloud password")
            XCTAssertTrue(try PendingUploadQueue.listCreations(environment: environment.creationQueue).isEmpty)
        }
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
    }

    func testCreateInCloudSurfacesGenericDescriptionForNonConflictUploadFailure() async throws {
        let viewModel = DatabaseCreationViewModel(
            environment: cloudEnvironment { _, _, _, _, _ in
                throw CloudProviderError.insufficientSpace
            }
        )
        viewModel.databaseName = "Cloud Vault"
        viewModel.password = "cloud password"
        viewModel.confirmPassword = "cloud password"

        let created = await viewModel.createInCloud(
            provider: CloudProviderKind.dropbox.rawValue,
            accountID: "acct-1",
            folderPath: nil
        )

        XCTAssertNil(created)
        XCTAssertEqual(viewModel.creationError, "Cloud creation may have succeeded. Open Cloud Recovery to keep or recover the encrypted copy.")
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
    }

    func testCreateInCloudSucceedsClearsSecretsAndRegistersCloudDatabase() async throws {
        let viewModel = DatabaseCreationViewModel(
            environment: cloudEnvironment { _, _, path, data, progress in
                progress(1)
                return Self.makeCreatedFile(path: path, data: data)
            }
        )
        viewModel.databaseName = "Cloud Vault"
        viewModel.password = "cloud password"
        viewModel.confirmPassword = "cloud password"

        let result = await viewModel.createInCloud(
            provider: CloudProviderKind.dropbox.rawValue,
            accountID: "acct-1",
            folderPath: "/Vaults"
        )
        let created = try XCTUnwrap(result)

        XCTAssertNil(viewModel.creationError)
        XCTAssertFalse(viewModel.isCreating)
        XCTAssertEqual(created.reference.filename, "Cloud Vault.kdbx")
        XCTAssertEqual(created.reference.cloudSyncMetadata?.fileId, "/Vaults/Cloud Vault.kdbx")
        XCTAssertEqual(viewModel.password, "")
        XCTAssertEqual(viewModel.confirmPassword, "")
        XCTAssertNil(viewModel.keyFileData)
        XCTAssertNil(viewModel.preparedDatabase)
        XCTAssertEqual(DatabaseListStore.databases.map(\.id), [created.reference.id])
    }

    func testCreateInCloudReturnsNilWithoutSurfacingACreationErrorWhenValidationFails() async throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.databaseName = "" // invalid name -> normalizedFilename throws before any service call

        let created = await viewModel.createInCloud(
            provider: CloudProviderKind.dropbox.rawValue,
            accountID: "acct-1",
            folderPath: nil
        )

        XCTAssertNil(created)
        XCTAssertNotNil(viewModel.validationError)
        XCTAssertNil(viewModel.creationError, "A validation failure must not also populate the creation-error slot")
    }

    // MARK: - clearSecrets / clearPreparedDatabase

    func testClearSecretsClearsPasswordConfirmPasswordAndKeyFileDataOnly() throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.password = "secret"
        viewModel.confirmPassword = "secret"
        let keyFileURL = try makeTemporaryFileURL(name: "MyKey.keyx", contents: Data("key-bytes".utf8))
        try viewModel.selectKeyFile(url: keyFileURL)

        viewModel.clearSecrets()

        XCTAssertEqual(viewModel.password, "")
        XCTAssertEqual(viewModel.confirmPassword, "")
        XCTAssertNil(viewModel.keyFileData, "clearSecrets() must scrub the raw key-file bytes")
        // Non-secret key-file metadata (filename/bookmark) is intentionally
        // left alone by clearSecrets(); clearKeyFile() is the API for that.
        XCTAssertEqual(viewModel.keyFileFilename, "MyKey.keyx")
        XCTAssertNotNil(viewModel.keyFileBookmarkData)
    }

    func testClearPreparedDatabaseOnlyClearsThePreparedDatabase() async throws {
        let viewModel = DatabaseCreationViewModel()
        viewModel.databaseName = "Personal"
        viewModel.password = "correct horse battery staple"
        viewModel.confirmPassword = "correct horse battery staple"
        _ = await viewModel.prepareForExport()
        XCTAssertNotNil(viewModel.preparedDatabase)
        let filenameBeforeClear = viewModel.preparedFilename

        viewModel.clearPreparedDatabase()

        XCTAssertNil(viewModel.preparedDatabase)
        // suggestedFilename (derived from databaseName) still stands in once
        // preparedDatabase is gone, so preparedFilename keeps returning the
        // same name rather than going empty.
        XCTAssertEqual(viewModel.preparedFilename, filenameBeforeClear)
    }

    func testDismissedPreparationDropsLatePreparedDatabase() async throws {
        let prepared = try await DatabaseCreationService.prepare(
            request: DatabasePreparationRequest(
                displayName: "Late Vault", password: "password", keyFileData: nil,
                keyFileBookmarkData: nil, keyFileFilename: nil
            )
        )
        let suspension = CreationSuspension<PreparedDatabase>()
        let viewModel = DatabaseCreationViewModel(preparationOperation: { _, _ in
            try await suspension.wait()
        })
        viewModel.databaseName = "Late Vault"
        viewModel.password = "password"
        viewModel.confirmPassword = "password"
        let preparation = Task { await viewModel.prepareForExport() }
        await suspension.waitUntilStarted()

        viewModel.cancelPendingCreation()
        await suspension.resolve(.success(prepared))
        let succeeded = await preparation.value

        XCTAssertFalse(succeeded)
        XCTAssertNil(viewModel.preparedDatabase)
        XCTAssertNil(viewModel.creationError)
        XCTAssertFalse(viewModel.isCreating)
        XCTAssertEqual(viewModel.password, "")
        XCTAssertEqual(viewModel.confirmPassword, "")
    }

    func testDismissedPreparationDropsLateError() async {
        let suspension = CreationSuspension<PreparedDatabase>()
        let viewModel = DatabaseCreationViewModel(preparationOperation: { _, _ in
            try await suspension.wait()
        })
        viewModel.databaseName = "Late Vault"
        viewModel.password = "password"
        viewModel.confirmPassword = "password"
        let preparation = Task { await viewModel.prepareForExport() }
        await suspension.waitUntilStarted()

        viewModel.cancelPendingCreation()
        await suspension.resolve(.failure(DatabaseCreationService.CreationError.generatedFileFailedToReopen))
        let succeeded = await preparation.value

        XCTAssertFalse(succeeded)
        XCTAssertNil(viewModel.preparedDatabase)
        XCTAssertNil(viewModel.creationError)
        XCTAssertFalse(viewModel.isCreating)
    }

    func testDismissedCloudCreationDoesNotReturnLateCommittedDatabase() async {
        let suspension = CreationSuspension<Void>()
        let viewModel = DatabaseCreationViewModel(
            environment: cloudEnvironment { _, _, path, data, _ in
                try await suspension.wait()
                return Self.makeCreatedFile(path: path, data: data)
            }
        )
        viewModel.databaseName = "Late Cloud Vault"
        viewModel.password = "password"
        viewModel.confirmPassword = "password"
        let creation = Task {
            await viewModel.createInCloud(provider: "dropbox", accountID: "acct-1", folderPath: nil)
        }
        await suspension.waitUntilStarted()

        viewModel.cancelPendingCreation()
        await suspension.resolve(.success(()))
        let created = await creation.value

        XCTAssertNil(created)
        XCTAssertNil(viewModel.creationError)
        XCTAssertFalse(viewModel.isCreating)
        XCTAssertEqual(viewModel.password, "")
        XCTAssertEqual(viewModel.confirmPassword, "")
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
        let queue = isolatedCreationQueue()
        let confirmed = try? PendingUploadQueue.listCreations(environment: queue).first
        XCTAssertEqual(confirmed?.intent.phase, .confirmed)
        if let confirmed {
            var environment = CloudFileCreationCoordinator.Environment.live
            environment.queue = queue
            environment.createFile = { _, _, _, _ in throw CloudProviderError.networkUnavailable }
            let recovered = try? CloudFileCreationCoordinator.resumeKnownRegistration(operationID: confirmed.intent.operationID, environment: environment)
            XCTAssertEqual(recovered?.filename, "Late Cloud Vault.kdbx")
            XCTAssertEqual(try? PendingUploadQueue.listCreations(environment: queue).first?.intent.phase, .completed)
        }
    }

    func testDismissedCloudCreationDropsLateError() async {
        let suspension = CreationSuspension<Void>()
        let viewModel = DatabaseCreationViewModel(
            environment: cloudEnvironment { _, _, path, data, _ in
                try await suspension.wait()
                return Self.makeCreatedFile(path: path, data: data)
            }
        )
        viewModel.databaseName = "Late Cloud Vault"
        viewModel.password = "password"
        viewModel.confirmPassword = "password"
        let creation = Task {
            await viewModel.createInCloud(provider: "dropbox", accountID: "acct-1", folderPath: nil)
        }
        await suspension.waitUntilStarted()

        viewModel.cancelPendingCreation()
        await suspension.resolve(.failure(CloudProviderError.insufficientSpace))
        let created = await creation.value

        XCTAssertNil(created)
        XCTAssertNil(viewModel.creationError)
        XCTAssertFalse(viewModel.isCreating)
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
    }

    // MARK: - Helpers

    /// A `.live` environment with only `createCloudFile` swapped for the given
    /// fake (plus fixed clock/UUID and no-op background tasks), so cloud tests
    /// still run the real DatabaseListStore validation/registration closures.
    private func cloudEnvironment(
        createCloudFile: @escaping @Sendable (
            String, String, String, Data, @escaping DatabaseCreationService.CloudProgressHandler
        ) async throws -> CloudCreatedFile
    ) -> DatabaseCreationService.Environment {
        var environment = DatabaseCreationService.Environment.live
        environment.now = { Date(timeIntervalSince1970: 1_700_000_000) }
        environment.id = { UUID() }
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.createCloudFile = createCloudFile
        environment.creationQueue = isolatedCreationQueue()
        return environment
    }

    private nonisolated static func makeCreatedFile(path: String, data: Data) -> CloudCreatedFile {
        CloudCreatedFile(
            file: CloudFile(
                id: path,
                name: (path as NSString).lastPathComponent,
                path: path,
                isFolder: false,
                modifiedDate: Date(timeIntervalSince1970: 1_700_000_001),
                size: Int64(data.count)
            ),
            metadata: CloudFileMetadata(
                modifiedDate: Date(timeIntervalSince1970: 1_700_000_001),
                contentHash: "created-hash",
                size: Int64(data.count),
                rev: "rev-created"
            )
        )
    }

    private func makeTemporaryFileURL(name: String, contents: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try contents.write(to: url, options: .atomic)
        return url
    }
}

private actor CreationSuspension<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            hasStarted = true
            startedContinuation?.resume()
            startedContinuation = nil
        }
    }

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func resolve(_ result: Result<Value, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

private actor PreparationCount {
    private(set) var value = 0
    func increment() { value += 1 }
}
