// Runs on both iOS and macOS. Tests below platform-gate only where the
// underlying API is genuinely unavailable: save/generate-password are
// `API_UNAVAILABLE(macos)`, one-time codes need macOS 15.
import AuthenticationServices
import CryptoKit
import LocalAuthentication
import os
import XCTest
import KDBXKit
@testable import KeeForge

/// Verifies that `CredentialProviderCoordinator.cleanup()` — the extension's
/// only "lock" — runs on every completion path: success, user cancel, error
/// alert dismissal, and extension-context cancellation.
@MainActor
final class CredentialProviderCoordinatorTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        resetAutoFillSettings()
    }

    override func tearDown() async throws {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        resetAutoFillSettings()
        try await super.tearDown()
    }

    /// The AutoFill settings this suite writes live in the App Group suite and
    /// survive the process, so they are cleared on both ends of every test —
    /// otherwise a leftover value silently changes an unrelated test's meaning.
    private func resetAutoFillSettings() {
        let sharedDefaults = AppGroupContainer.defaults
        sharedDefaults.removeObject(forKey: "KeeForge.passwordGeneratorOptions")
        sharedDefaults.removeObject(forKey: "KeeForge.quickAutoFillEnabled")
        sharedDefaults.removeObject(forKey: "KeeForge.autoFillCopyTOTP")
        sharedDefaults.removeObject(forKey: "KeeForge.autoUnlockWithFaceID")
        sharedDefaults.removeObject(forKey: "KeeForge.quickUnlockPasswordInterval")
        sharedDefaults.removeObject(forKey: "KeeForge.successfulAutoFillCount")
    }

    #if os(iOS)
    func testGeneratePassphraseUsesSavedOptionsForSilentAndInteractiveRequests() throws {
        // XCTest runs a test method whatever its `@available`, so gate at run time.
        guard #available(iOS 26.2, *) else {
            throw XCTSkip("Generate-password requests require iOS 26.2")
        }
        SettingsService.passwordGeneratorOptions = .init(mode: .passphrase, wordCount: 7, separator: "::")
        let request = ASGeneratePasswordsRequest(
            serviceIdentifier: githubServiceIdentifier(),
            passwordFieldPasswordRules: nil,
            confirmPasswordFieldPasswordRules: nil,
            passwordRulesFromQuirks: nil
        )
        let (coordinator, presenter) = makeCoordinator()
        coordinator.performWithoutUserInteraction(generatePasswordsRequest: request)
        let silent = try XCTUnwrap(presenter.completedGeneratedPasswords?.first)
        XCTAssertEqual(silent.components(separatedBy: "::").count, 7)
        XCTAssertNil(coordinator.sessionKey)

        presenter.completedGeneratedPasswords = nil
        coordinator.prepareInterface(for: request)
        coordinator.presentationDidBecomeActive()
        var prompt = try XCTUnwrap(presenter.generatedPasswordPrompt)
        XCTAssertEqual(prompt.password.components(separatedBy: "::").count, 7)
        prompt.onRegenerate()
        prompt = try XCTUnwrap(presenter.generatedPasswordPrompt)
        XCTAssertEqual(prompt.password.components(separatedBy: "::").count, 7)
        prompt.onUse()
        XCTAssertEqual(presenter.completedGeneratedPasswords, [prompt.password])
        XCTAssertNil(coordinator.sessionKey)

        presenter.completedGeneratedPasswords = nil
        coordinator.prepareInterface(for: request)
        coordinator.presentationDidBecomeActive()
        try XCTUnwrap(presenter.generatedPasswordPrompt).onCancel()
        XCTAssertNil(presenter.completedGeneratedPasswords)
        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
    }
    #endif

    func test_oldURLAdditionCallback_doesNotCancelReplacementRequest() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "github.com legacy",
            username: "octocat",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://legacy.github.com"
        )
        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)
        coordinator.activeDatabaseReference = try seedResolvableDefaultDatabase()
        coordinator.presentPasswordMatchesOrFinish()
        let oldPicker = try XCTUnwrap(presenter.searchView)
        XCTAssertEqual(oldPicker.possibleEntries.map(\.id), [entry.id])

        coordinator.presentPasswordMatchesOrFinish()
        coordinator.parsedMeta = nil
        try XCTUnwrap(oldPicker.urlAddition).onAdd(entry)
        XCTAssertNil(presenter.cancelledError, "An obsolete confirmation must not affect the replacement picker")
        XCTAssertNotNil(coordinator.sessionKey)

        coordinator.cancelRequest(code: .userCanceled)
        presenter.isPresentationActive = false
        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        try XCTUnwrap(oldPicker.urlAddition).onAdd(entry)

        XCTAssertEqual(presenter.cancelledErrorCodes, [.userCanceled])
        XCTAssertTrue(coordinator.pendingUnlock)
        XCTAssertNil(presenter.completedCredential)
        coordinator.cancelRequest(code: .userCanceled)
    }

    func test_oldPickerCancellationDoesNotCancelReplacementRequest() throws {
        for kind in ["password", "code", "text"] {
            let (coordinator, presenter) = makeCoordinator()
            presenter.isPresentationActive = false
            let key = SymmetricKey(size: .bits256)
            let entry = KPEntry(
                title: "GitHub", username: "user",
                password: try EncryptedValue.encrypt("secret", using: key),
                url: "https://github.com",
                totpConfig: TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key))
            )
            switch kind {
            case "password": coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
            case "code": coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
            default: coordinator.prepareTextInsertion()
            }
            seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: key)
            presenter.isPresentationActive = true
            switch kind {
            case "password": coordinator.presentPasswordMatchesOrFinish()
            case "code": coordinator.presentOTCMatchesOrFinish()
            default: coordinator.presentTextInsertionPicker()
            }
            let oldPicker = try XCTUnwrap(presenter.searchView)

            presenter.isPresentationActive = false
            coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
            seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: key)
            oldPicker.onSelect(entry)
            oldPicker.onSelectPossible(entry)
            oldPicker.onCancel()

            XCTAssertNil(presenter.completedCredential, kind)
            XCTAssertNil(presenter.completedOneTimeCode, kind)
            XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty, kind)
            XCTAssertNotNil(coordinator.sessionKey, kind)
            XCTAssertTrue(coordinator.pendingUnlock, kind)
            XCTAssertFalse(coordinator.hasPendingTextInsertion, kind)
            XCTAssertNil(presenter.insertedText, kind)
            coordinator.cancelRequest(code: .userCanceled)
            XCTAssertEqual(presenter.cancelledErrorCodes, [.userCanceled])
            assertCleanedUp(coordinator)
        }
    }

    func test_possibleMatchAddURL_offeredOnlyForWritableDatabases() throws {
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "Sibling",
            username: "sibling",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://tro.sitio.com/login"
        )
        let writable = try seedResolvableDefaultDatabase()
        var readOnly = writable
        readOnly.isReadOnly = true
        let cases: [(name: String, reference: DatabaseReference, format: KDBXContainer.FileVersion, offersAddURL: Bool)] = [
            ("writable KDBX 4", writable, .kdbx4(minor: 0), true),
            ("read-only reference", readOnly, .kdbx4(minor: 0), false),
            ("legacy KDBX 3.1", writable, .kdbx3_1, false)
        ]

        for testCase in cases {
            let (coordinator, presenter) = makeCoordinator()
            coordinator.serviceIdentifiers = [
                ASCredentialServiceIdentifier(identifier: "https://acs.sitio.com", type: .URL)
            ]
            seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)
            coordinator.activeDatabaseReference = testCase.reference
            coordinator.parsedFormatVersion = testCase.format

            coordinator.presentPasswordMatchesOrFinish()

            let searchView = try XCTUnwrap(presenter.searchView, testCase.name)
            XCTAssertEqual(searchView.possibleEntries.map(\.id), [entry.id], testCase.name)
            XCTAssertEqual(searchView.urlAddition != nil, testCase.offersAddURL, testCase.name)

            searchView.onSelectPossible(entry)
            XCTAssertEqual(
                presenter.completedCredential?.user,
                "sibling",
                "Selecting a possible match must still fill: \(testCase.name)"
            )
        }
    }

    // MARK: - Adding the requested website to a chosen entry (#122)

    /// The reporter's case: a credential stored without the site's URL, found
    /// through search. Confirming saves only the request's scheme and host as
    /// the next `KP2A_URL_<n>`, leaves every other field alone (TOTP, a
    /// protected field, history), backs up the old file, refreshes the shared
    /// copy, and fills.
    func test_searchSelectedEntry_addURL_savesTheRequestedHostAndFills() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let original = try makeFixtureWithRichTwitterEntry()
        try seedDatabaseBytes(original, for: database)
        defer {
            try? FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: database))
        }

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(
            coordinator,
            presenter,
            serviceIdentifier: ASCredentialServiceIdentifier(
                identifier: "https://Login.Example.test/signin?next=%2Fhome",
                type: .URL
            )
        )
        XCTAssertTrue(searchView.possibleEntries.isEmpty, "The entry is reachable only through search")
        let twitter = try XCTUnwrap(searchView.searchEntries.first { $0.title == "Twitter" })
        XCTAssertTrue(twitter.additionalURLs.isEmpty)
        let addition = try XCTUnwrap(searchView.urlAddition)
        XCTAssertEqual(addition.host, "login.example.test")
        XCTAssertEqual(addition.url, "https://login.example.test")
        XCTAssertFalse(addition.isStored(on: twitter))

        let finished = expectation(description: "request finished")
        presenter.onCompleteRequest = { _ in finished.fulfill() }
        presenter.onCancelRequest = { _ in finished.fulfill() }
        addition.onAdd(twitter)
        await fulfillment(of: [finished], timeout: 60)

        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)
        XCTAssertEqual(presenter.completedCredential?.user, twitter.username)
        XCTAssertEqual(presenter.completedCredential?.password, "twitterpass123")

        #if os(iOS)
        let savedFile = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: database))
        #else
        let savedFile = DatabaseListStore.cacheLocation(for: database)
        #endif
        let sessionKey = SymmetricKey(size: .bits256)
        let savedRoot = try KDBXParser.parse(
            data: Data(contentsOf: savedFile),
            password: "testpassword123",
            sessionKey: sessionKey
        )
        let saved = try XCTUnwrap(savedRoot.allEntries.first { $0.id == twitter.id })
        var expectedFields = twitter.customFields
        expectedFields["KP2A_URL_1"] = "https://login.example.test"
        XCTAssertEqual(saved.customFields, expectedFields)
        XCTAssertEqual(saved.title, twitter.title)
        XCTAssertEqual(saved.username, twitter.username)
        XCTAssertEqual(saved.url, twitter.url)
        XCTAssertEqual(saved.notes, twitter.notes)
        XCTAssertEqual(saved.tags, twitter.tags)
        XCTAssertEqual(try saved.password.decrypt(using: sessionKey), "twitterpass123")
        XCTAssertEqual(try saved.totpConfig?.secret.decrypt(using: sessionKey), "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(saved.protectedStringKeys, twitter.protectedStringKeys)
        XCTAssertTrue(saved.protectedStringKeys.contains("PIN"))
        XCTAssertEqual(saved.customFields["PIN"], "4321")
        XCTAssertEqual(saved.history.count, twitter.history.count + 1, "The update pushes one version")
        XCTAssertTrue(saved.history.contains { $0.title == "Twitter (old)" }, "Earlier history is kept")

        let savedBytes = try Data(contentsOf: savedFile)
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: database)),
            savedBytes,
            "AutoFill reads the shared copy next time"
        )
        let backups = try FileManager.default.contentsOfDirectory(
            at: DatabaseListStore.databaseBackupDirectoryURL(for: database),
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(
            try backups.contains { try Data(contentsOf: $0) == original },
            "The file as it was before the save is backed up"
        )
    }

    /// The whole path through a real file: unlock, add the passkey to a login
    /// with a code, a protected field and history, and reopen what was saved.
    func test_passkeyRegistration_addsThePasskeyToAnExistingEntryInTheSavedFile() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let original = try makeFixtureWithRichTwitterEntry()
        try seedDatabaseBytes(original, for: database)
        defer {
            try? FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: database))
        }
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        coordinator.prepareInterface(forPasskeyRegistration: ASPasskeyCredentialRequest(
            credentialIdentity: ASPasskeyCredentialIdentity(
                relyingPartyIdentifier: "example.test",
                userName: "alice@example.test",
                credentialID: Data(),
                userHandle: Data("user-handle".utf8),
                recordIdentifier: nil
            ),
            clientDataHash: Data(repeating: 7, count: 32),
            userVerificationPreference: .preferred,
            supportedAlgorithms: [.ES256]
        ))
        coordinator.presentationDidBecomeActive()
        let creatorPresented = expectation(description: "creator presented")
        presenter.onPasskeyCreatorPresented = { creatorPresented.fulfill() }
        try XCTUnwrap(presenter.unlockPrompt).onSubmitPassword("testpassword123")
        await fulfillment(of: [creatorPresented], timeout: 60)
        let creator = try XCTUnwrap(presenter.passkeyCreator)
        let choices = try XCTUnwrap(creator.context.existingEntries)
        let twitter = try XCTUnwrap(choices.allEntries.first { $0.title == "Twitter" })

        let outcome = await creator.onSave(.existingEntry(id: twitter.id))

        guard case .completed = outcome else { return XCTFail("Expected the save to complete, got \(outcome)") }
        #if os(iOS)
        let savedFile = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: database))
        #else
        let savedFile = DatabaseListStore.cacheLocation(for: database)
        #endif
        let sessionKey = SymmetricKey(size: .bits256)
        func entries(of data: Data) throws -> [KPEntry] {
            try KDBXParser.parse(data: data, password: "testpassword123", sessionKey: sessionKey).allEntries
        }
        let before = try entries(of: original)
        let after = try entries(of: Data(contentsOf: savedFile))
        XCTAssertEqual(after.map(\.id), before.map(\.id), "No entry is added, removed or moved")
        let saved = try XCTUnwrap(after.first { $0.id == twitter.id })

        let passkey = try XCTUnwrap(saved.passkeyCredential)
        let registration = try XCTUnwrap(presenter.completedRegistration)
        XCTAssertEqual(passkey.credentialIDData, registration.credentialID)
        XCTAssertEqual(passkey.relyingParty, "example.test")
        let signingKey = try PasskeyCrypto.privateKey(fromPEM: passkey.privateKeyPEM(using: sessionKey))
        let publicKeyX = Data(signingKey.publicKey.x963Representation.dropFirst(1).prefix(32))
        XCTAssertNotNil(registration.attestationObject.range(of: publicKeyX))

        XCTAssertEqual(saved.customFields.filter { !PasskeyCredential.allFieldKeys.contains($0.key) }, twitter.customFields)
        XCTAssertEqual(saved.title, twitter.title)
        XCTAssertEqual(saved.username, twitter.username)
        XCTAssertEqual(saved.url, twitter.url)
        XCTAssertEqual(saved.notes, twitter.notes)
        XCTAssertEqual(saved.tags, twitter.tags)
        XCTAssertEqual(saved.otpURL, twitter.otpURL)
        XCTAssertEqual(try saved.password.decrypt(using: sessionKey), "twitterpass123")
        XCTAssertEqual(try saved.totpConfig?.secret.decrypt(using: sessionKey), "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(saved.protectedStringKeys, twitter.protectedStringKeys.union([
            PasskeyCredential.credentialIDKey,
            PasskeyCredential.privateKeyPEMKey,
            PasskeyCredential.userHandleKey,
        ]))
        XCTAssertEqual(saved.history.count, twitter.history.count + 1)
        XCTAssertTrue(saved.history.allSatisfy { !$0.hasPasskey })
        assertCleanedUp(coordinator)
    }

    /// A file changed since unlock refuses the save, but the user asked for
    /// a fill: it completes with the entry as opened and writes nothing.
    func test_searchSelectedEntry_addURL_conflictStillFillsAndWritesNothing() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let fixture = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        try seedDatabaseBytes(fixture, for: database)

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(
            coordinator,
            presenter,
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "https://login.example.test", type: .URL)
        )
        let twitter = try XCTUnwrap(searchView.searchEntries.first { $0.title == "Twitter" })
        let changedElsewhere = fixture + Data([0])
        try seedDatabaseBytes(changedElsewhere, for: database)

        try await addWebsiteAndWaitForCompletion(searchView, entry: twitter, presenter: presenter)

        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)
        XCTAssertEqual(presenter.completedCredential?.user, twitter.username)
        XCTAssertEqual(presenter.completedCredential?.password, "twitterpass123")
        #if os(iOS)
        let file = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: database))
        #else
        let file = DatabaseListStore.cacheLocation(for: database)
        #endif
        XCTAssertEqual(try Data(contentsOf: file), changedElsewhere, "The conflicting file is left alone")
        assertCleanedUp(coordinator)
    }

    func test_searchSelectedEntry_addURL_saveErrorStillFills() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)
        let saveAttempts = OSAllocatedUnfairLock(initialState: 0)
        var failingSave = AutoFillSaveCoordinator.Environment.live
        failingSave.saveDraft = { _, _, _, _ in
            saveAttempts.withLock { $0 += 1 }
            throw SaveError.databaseLocationUnavailable
        }
        coordinator.saveEnvironment = failingSave

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(
            coordinator,
            presenter,
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "https://login.example.test", type: .URL)
        )
        let twitter = try XCTUnwrap(searchView.searchEntries.first { $0.title == "Twitter" })

        try await addWebsiteAndWaitForCompletion(searchView, entry: twitter, presenter: presenter)

        XCTAssertEqual(saveAttempts.withLock { $0 }, 1, "The throwing save path must have been reached before falling back to fill")
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)
        XCTAssertEqual(presenter.completedCredential?.user, twitter.username)
        XCTAssertEqual(presenter.completedCredential?.password, "twitterpass123")
        assertCleanedUp(coordinator)
    }

    /// An entry that already stores the host, here as an additional URL with
    /// a `www.` prefix, gets no action, and a stale confirmation fills without
    /// writing. Putting the entry in `parsedRootGroup` and failing inside
    /// `saveDraft` proves the duplicate-host guard itself prevents any save.
    func test_urlAddition_entryAlreadyStoringTheHost_isNotOfferedAndFillsWithoutSaving() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "Login",
            username: "alex",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://example.org",
            customFields: ["KP2A_URL_1": "https://WWW.login.example.test/account"]
        )
        coordinator.serviceIdentifiers = [
            ASCredentialServiceIdentifier(identifier: "https://login.example.test/signin", type: .URL)
        ]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)
        coordinator.parsedRootGroup = KPGroup(name: "Root", entries: [entry])
        let saveAttempts = OSAllocatedUnfairLock(initialState: 0)
        var forbidSave = AutoFillSaveCoordinator.Environment.live
        forbidSave.saveDraft = { _, _, _, _ in
            saveAttempts.withLock { $0 += 1 }
            XCTFail("Must not attempt to save an entry that already stores the host")
            throw SaveError.databaseLocationUnavailable
        }
        coordinator.saveEnvironment = forbidSave
        let database = try seedResolvableDefaultDatabase()
        coordinator.activeDatabaseReference = database
        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertEqual(searchView.entries.map(\.id), [entry.id])
        let addition = try XCTUnwrap(searchView.urlAddition)
        XCTAssertTrue(addition.isStored(on: entry), "The picker hides the action for this entry")

        let finished = expectation(description: "request finished")
        presenter.onCompleteRequest = { _ in finished.fulfill() }
        presenter.onCancelRequest = { _ in finished.fulfill() }
        addition.onAdd(entry)
        await fulfillment(of: [finished], timeout: 10)

        XCTAssertEqual(saveAttempts.withLock { $0 }, 0)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)
        XCTAssertEqual(presenter.completedCredential?.user, "alex")
        let fileURL = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: database))
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("fixture".utf8), "Nothing may be written")
    }

    /// Search results get the action under the same rule as possible
    /// matches: a writable KDBX 4 database and a request naming a website.
    func test_searchResultAddURL_offeredOnlyForWritableDatabasesAndWebsites() throws {
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "Unrelated",
            username: "user",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://unrelated.test"
        )
        let website = ASCredentialServiceIdentifier(identifier: "https://login.example.test", type: .URL)
        let writable = try seedResolvableDefaultDatabase()
        var readOnly = writable
        readOnly.isReadOnly = true
        let cases: [(name: String, reference: DatabaseReference, format: KDBXContainer.FileVersion, identifiers: [ASCredentialServiceIdentifier], offersAddURL: Bool)] = [
            ("writable KDBX 4", writable, .kdbx4(minor: 0), [website], true),
            ("read-only reference", readOnly, .kdbx4(minor: 0), [website], false),
            ("legacy KDBX 3.1", writable, .kdbx3_1, [website], false),
            ("no service identifier", writable, .kdbx4(minor: 0), [], false)
        ]

        for testCase in cases {
            let (coordinator, presenter) = makeCoordinator()
            coordinator.serviceIdentifiers = testCase.identifiers
            seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)
            coordinator.activeDatabaseReference = testCase.reference
            coordinator.parsedFormatVersion = testCase.format

            coordinator.presentPasswordMatchesOrFinish()

            let searchView = try XCTUnwrap(presenter.searchView, testCase.name)
            XCTAssertTrue(searchView.possibleEntries.isEmpty, testCase.name)
            XCTAssertEqual(searchView.searchEntries.map(\.id), [entry.id], testCase.name)
            XCTAssertEqual(searchView.urlAddition != nil, testCase.offersAddURL, testCase.name)
        }
    }

    func test_urlAddition_takesOnlySchemeHostAndPortFromTheServiceIdentifier() {
        let cases: [(identifier: ASCredentialServiceIdentifier, host: String?, url: String?)] = [
            (.init(identifier: "https://Login.Example.com/path?token=abc#frag", type: .URL), "login.example.com", "https://login.example.com"),
            (.init(identifier: "example.com.", type: .domain), "example.com", "https://example.com"),
            (.init(identifier: "http://intranet.local:8080/login", type: .URL), "intranet.local:8080", "http://intranet.local:8080"),
            (.init(identifier: "login.example.com/signin", type: .URL), "login.example.com", "https://login.example.com"),
            (.init(identifier: "", type: .URL), nil, nil)
        ]
        for testCase in cases {
            let website = AutoFillURLAddition.requestedWebsite(in: [testCase.identifier])
            XCTAssertEqual(website?.host, testCase.host, testCase.identifier.identifier)
            XCTAssertEqual(website?.url, testCase.url, testCase.identifier.identifier)
        }
        XCTAssertNil(AutoFillURLAddition.requestedWebsite(in: []))
    }

    /// The confirmation's caution line appears when no saved URL shares the
    /// host's registrable domain, the case a lookalike phishing page produces.
    func test_urlAddition_sharesRegistrableDomainOnlyWithRelatedSavedURLs() throws {
        let addition = AutoFillURLAddition(host: "login.example.com", url: "https://login.example.com") { _ in }
        let sessionKey = SymmetricKey(size: .bits256)
        func entry(url: String, extra: [String: String] = [:]) throws -> KPEntry {
            KPEntry(
                title: "Entry",
                username: "user",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: url,
                customFields: extra
            )
        }

        XCTAssertTrue(addition.sharesRegistrableDomain(with: try entry(url: "https://www.example.com/account")))
        XCTAssertTrue(addition.sharesRegistrableDomain(with: try entry(url: "https://other.test", extra: ["KP2A_URL_1": "https://example.com"])))
        XCTAssertFalse(addition.sharesRegistrableDomain(with: try entry(url: "https://examp1e.com")))
        XCTAssertFalse(addition.sharesRegistrableDomain(with: try entry(url: "https://example.com.evil.test")))
        let noURLs = try entry(url: "")
        XCTAssertTrue(addition.savedURLs(of: noURLs).isEmpty, "An entry with no websites shows no caution")
        XCTAssertFalse(addition.isStored(on: noURLs))
    }

    // MARK: - Required cleanup-path tests

    func test_requestPreparedBeforeAppearance_waitsForActivePresentation() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        presenter.isPresentationActive = false

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])

        XCTAssertNil(presenter.unlockPrompt)

        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()

        XCTAssertNotNil(presenter.unlockPrompt)
    }

    func test_requestPreparedAfterAppearance_activatesPresentation() async throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        presenter.isPresentationActive = true
        let promptPresented = expectation(description: "unlock prompt presented")
        presenter.onUnlockPromptPresented = { promptPresented.fulfill() }

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])

        await fulfillment(of: [promptPresented], timeout: 1)
        XCTAssertNotNil(presenter.unlockPrompt)
    }

    /// Device repro: the unlock finishes while the shell is off screen behind
    /// the biometric sheet. The picker must present on reactivation instead of
    /// being silently dropped, and the request must stay alive throughout.
    func test_pickerAfterUnlockWhileShellOffScreen_presentsOnReactivation() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        presenter.isPresentationActive = false
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "Example",
            username: "user",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://example.com/login"
        )

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()
        XCTAssertNotNil(presenter.unlockPrompt)

        // The biometric sheet takes the shell off screen; the unlock lands
        // while it is away, with nothing in the vault matching the request.
        presenter.isPresentationActive = false
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)
        coordinator.presentPasswordMatchesOrFinish()

        XCTAssertNil(presenter.searchView, "An off-screen shell cannot present; the picker must wait")
        XCTAssertEqual(presenter.cancelledErrorCodes, [], "A deferred picker must not cancel the request")

        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()

        let searchView = try XCTUnwrap(presenter.searchView, "The deferred picker must present on reactivation")
        XCTAssertTrue(searchView.entries.isEmpty)
        XCTAssertEqual(searchView.searchEntries.map(\.title), ["Example"])
        XCTAssertEqual(searchView.initialSearchText, "")
        XCTAssertEqual(presenter.cancelledErrorCodes, [])

        // The replayed picker is fully live: selecting still completes.
        searchView.onSelect(entry)
        let credential = try XCTUnwrap(presenter.completedCredential)
        XCTAssertEqual(credential.user, "user")
        XCTAssertEqual(credential.password, "secret")
        assertCleanedUp(coordinator)
    }

    /// UIKit can refuse a modal without an error even while the shell looks
    /// active; the coordinator must notice and re-queue the presentation.
    func test_pickerDroppedByUIKitDespiteActiveShell_isRequeuedAndReplays() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        presenter.didAttachPresentedContent = false
        coordinator.presentPasswordMatchesOrFinish()
        XCTAssertEqual(presenter.cancelledErrorCodes, [], "A dropped picker must not cancel the request")

        presenter.didAttachPresentedContent = true
        presenter.searchView = nil
        coordinator.presentationDidBecomeActive()

        let searchView = try XCTUnwrap(presenter.searchView, "The dropped picker must re-present on activation")
        XCTAssertEqual(searchView.entries.count, 2)
    }

    func test_newRequestDropsDeferredPresentationOfPreviousRequest() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        presenter.isPresentationActive = false
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        coordinator.presentPasswordMatchesOrFinish()
        XCTAssertNil(presenter.searchView, "The picker must defer while the shell is off screen")

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()

        XCTAssertNil(presenter.searchView, "A superseded picker must not replay into the new request")
        XCTAssertNotNil(presenter.unlockPrompt, "The new request presents its own unlock flow")
    }

    func test_cleanup_runsOnCancel() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        coordinator.presentationDidBecomeActive()

        let prompt = try XCTUnwrap(presenter.unlockPrompt, "Unlock prompt should be requested")
        // Simulate an unlocked vault that must be torn down on cancel.
        seedUnlockedVaultState(coordinator)

        prompt.onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_cleanup_runsOnError() async throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        coordinator.presentationDidBecomeActive()

        let prompt = try XCTUnwrap(presenter.unlockPrompt, "Unlock prompt should be requested")
        // Simulate stale vault state that must be torn down when the user
        // dismisses the error alert.
        seedUnlockedVaultState(coordinator)

        let errorPresented = expectation(description: "unlock error presented")
        presenter.onUnlockErrorPresented = { errorPresented.fulfill() }

        // The seeded default database has no valid KDBX bytes behind it (the
        // bookmarked file is a placeholder, no cached copy), so unlocking fails.
        prompt.onSubmitPassword("wrong-password")
        await fulfillment(of: [errorPresented], timeout: 10)

        let unlockError = try XCTUnwrap(presenter.unlockError)
        XCTAssertNotNil(coordinator.sessionKey, "State should survive until the error alert is dismissed")

        unlockError.onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_cleanup_runsOnSuccessfulCompletion() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        var sessionKeyWasNilAtCompletion = false
        presenter.onCompleteRequest = { _ in
            sessionKeyWasNilAtCompletion = coordinator.sessionKey == nil
        }

        try fillBySelectingFromPicker(coordinator, presenter, entry: entry)

        let credential = try XCTUnwrap(presenter.completedCredential)
        XCTAssertEqual(credential.user, "octocat")
        XCTAssertEqual(credential.password, "hunter2")
        XCTAssertTrue(
            sessionKeyWasNilAtCompletion,
            "cleanup() must run before the credential is handed to the shell"
        )
        assertCleanedUp(coordinator)
    }

    func test_completeRequest_resolvesFieldReferencesAgainstTheWholeTree() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        // In a non-searchable group, so it is never in `parsedEntries` — the
        // reference must still find it through the whole tree.
        let source = KPEntry(
            title: "Corporate SSO",
            username: "jane@corp.example",
            password: try EncryptedValue.encrypt("sso-secret", using: sessionKey)
        )
        let alias = KPEntry(
            title: "Intranet",
            username: "{REF:U@T:Corporate SSO}",
            password: try EncryptedValue.encrypt("{REF:P@I:\(source.id.kdbxHexString)}", using: sessionKey),
            url: "https://intranet.corp.example"
        )
        seedUnlockedVaultState(coordinator, entries: [alias], sessionKey: sessionKey)
        coordinator.parsedRootGroup = KPGroup(
            name: "Root",
            entries: [alias],
            groups: [KPGroup(name: "Hidden", entries: [source], searchingEnabled: .disabled)]
        )

        coordinator.completeRequest(with: alias)

        let credential = try XCTUnwrap(presenter.completedCredential)
        XCTAssertEqual(credential.user, "jane@corp.example")
        XCTAssertEqual(credential.password, "sso-secret")
        assertCleanedUp(coordinator)
    }

    func test_completeRequest_resolvesAUsernameThatReferencesAPassword() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let source = KPEntry(title: "Token", password: try EncryptedValue.encrypt("token-value", using: sessionKey))
        let alias = KPEntry(
            title: "API",
            username: "{REF:P@I:\(source.id.kdbxHexString)}",
            password: try EncryptedValue.encrypt("api-secret", using: sessionKey),
            url: "https://api.example.com"
        )
        seedUnlockedVaultState(coordinator, entries: [alias, source], sessionKey: sessionKey)
        coordinator.parsedRootGroup = KPGroup(name: "Root", entries: [alias, source])

        coordinator.completeRequest(with: alias)

        let credential = try XCTUnwrap(presenter.completedCredential)
        XCTAssertEqual(credential.user, "token-value", "AutoFill's own authentication clears protected targets")
        XCTAssertEqual(credential.password, "api-secret")
    }

    func test_terminalCompletionIsDeliveredExactlyOnce() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        coordinator.completeRequest(with: entry)
        coordinator.cancelRequest(code: .failed)

        XCTAssertEqual(presenter.cancelledErrorCodes, [], "A completed request must not be cancelled again")
        XCTAssertNotNil(presenter.completedCredential)
    }

    func test_completedFillCountsTowardReviewPromptOnce_cancelDoesNot() throws {
        let (coordinator, _) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)
        coordinator.completeRequest(with: entry)
        coordinator.completeRequest(with: entry)
        XCTAssertEqual(SettingsService.successfulAutoFillCount, 1)

        let (cancelledCoordinator, _) = makeCoordinator()
        cancelledCoordinator.cancelRequest(code: .userCanceled)
        XCTAssertEqual(SettingsService.successfulAutoFillCount, 1)
    }

    func test_cancelDuringUnlockInvalidatesLateContinuation() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseReference = try seedResolvableDefaultDatabase()
        coordinator.activeDatabaseReference = databaseReference

        let unlockEntered = expectation(description: "unlock task entered its async seam")
        let unlockCancelled = expectation(description: "unlock task observed cancellation")
        coordinator.unlockWorkOverride = {
            unlockEntered.fulfill()
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                unlockCancelled.fulfill()
                throw error
            }
        }

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        coordinator.presentUnlockPromptIfNeeded()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)
        prompt.onChooseBiometrics()

        await fulfillment(of: [unlockEntered], timeout: 1)
        coordinator.cancelRequest(code: .userCanceled)
        await fulfillment(of: [unlockCancelled], timeout: 1)

        XCTAssertEqual(presenter.cancelledErrorCodes, [.userCanceled])
        XCTAssertNil(presenter.searchView, "A cancelled unlock must not present a late picker")
        assertCleanedUp(coordinator)

        presenter.unlockPrompt = nil
        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        coordinator.presentationDidBecomeActive()
        XCTAssertNotNil(presenter.unlockPrompt, "A new request must present its unlock prompt")
    }

    func test_hardwareKeyDatabase_refusesPasswordUnlockWithExplanation() async throws {
        let (coordinator, presenter) = makeCoordinator()
        var reference = try seedResolvableDefaultDatabase()
        reference.hardwareKey = HardwareKeyConfiguration(transport: .nfc, slot: .two)
        DatabaseListStore.testUpsert(reference)
        presenter.isPresentationActive = true

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        coordinator.presentUnlockPromptIfNeeded()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)
        XCTAssertNil(prompt.biometricOptionTitle, "The stored key is only a pre-key; biometrics alone cannot open it")

        let errorPresented = expectation(description: "unlock error presented")
        presenter.onUnlockErrorPresented = { errorPresented.fulfill() }
        prompt.onSubmitPassword("testpassword123")
        await fulfillment(of: [errorPresented], timeout: 10)

        let message = try XCTUnwrap(presenter.unlockError?.message)
        XCTAssertTrue(message.contains("YubiKey"), message)
        XCTAssertNil(coordinator.sessionKey)
    }

    #if os(macOS)
    /// Mac AutoFill asks a USB YubiKey for the file's challenge, opens the
    /// vault read-only, and stores only the pre-key and no express key.
    func test_hardwareKeyDatabase_unlocksOverUSBReadOnlyAndStoresOnlyThePreKey() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let fixture = KDBXTestFixture.challengeResponse
        var reference = try seedResolvableDefaultDatabase()
        reference.hardwareKey = HardwareKeyConfiguration(transport: .usb, slot: .two)
        DatabaseListStore.testUpsert(reference)
        let data = try fixture.data(in: Bundle(for: Self.self))
        try seedDatabaseBytes(data, for: reference)
        var requests: [(challenge: Data, configuration: HardwareKeyConfiguration)] = []
        coordinator.hardwareKeyTransports = { [.usb] }
        coordinator.hardwareKeyResponse = { challenge, configuration in
            requests.append((challenge, configuration))
            return YubiKeyEmulator.response(to: challenge)
        }
        let persisted = PersistedQuickUnlockKeys()
        coordinator.persistLocalQuickUnlockKeys = { keys, _, masterKeyEntered in
            persisted.record(keys, masterKeyEntered: masterKeyEntered)
            return true
        }

        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        coordinator.prepareCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)]
        )
        let searchView = try await unlockPreparedRequestAndPresentSearch(
            coordinator, presenter, password: fixture.password
        )

        XCTAssertEqual(requests.map(\.challenge), [try ChallengeResponseKey.challenge(forDatabase: data)])
        XCTAssertEqual(requests.map(\.configuration), [reference.hardwareKey])
        XCTAssertEqual(searchView.searchEntries.map(\.username), ["yubikey-user"])
        XCTAssertTrue(coordinator.sessionUsesHardwareKey)
        let stored = try XCTUnwrap(persisted.last)
        let preKey = try KDBXCrypto.preKey(password: fixture.password, keyFileData: nil)
        XCTAssertEqual(stored.storedKey.withUnsafeBytes { Data($0) }, preKey.withUnsafeBytes { Data($0) })
        XCTAssertNil(stored.expressKey)
    }

    /// A silent fill never asks a YubiKey: a touch needs the interactive path.
    func test_hardwareKeyDatabase_silentFillRequiresInteraction() async throws {
        SettingsService.quickAutoFillEnabled = true
        let (coordinator, presenter) = makeCoordinator()
        var reference = try seedResolvableDefaultDatabase()
        reference.hardwareKey = HardwareKeyConfiguration(transport: .usb, slot: .two)
        DatabaseListStore.testUpsert(reference)
        coordinator.hardwareKeyTransports = { [.usb] }
        coordinator.hasQuickUnlockKey = { _ in true }
        var keyReads = 0
        coordinator.biometricQuickUnlockKeys = { _, _ in
            keyReads += 1
            throw CancellationError()
        }
        let identity = ASPasswordCredentialIdentity(
            serviceIdentifier: githubServiceIdentifier(),
            user: "octocat",
            recordIdentifier: nil
        )

        coordinator.provideCredentialWithoutUserInteraction(for: identity)

        XCTAssertEqual(presenter.cancelledError?.code, .userInteractionRequired)
        XCTAssertEqual(keyReads, 0)
    }
    #endif

    // MARK: - Additional cleanup paths the pre-existing suite did not cover

    func test_cleanup_runsOnSearchViewCancel() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = [
            KPEntry(
                title: "GitHub",
                username: "octocat",
                password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
                url: "https://github.com/login"
            ),
            KPEntry(
                title: "GitHub Work",
                username: "worktocat",
                password: try EncryptedValue.encrypt("hunter3", using: sessionKey),
                url: "https://github.com/enterprise"
            ),
        ]

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView, "Multiple matches should present the search view")
        XCTAssertEqual(searchView.entries.count, 2)

        searchView.onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_cleanup_runsOnReadOnlyNoticeDismissal() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedUnlockedVaultState(coordinator)

        coordinator.presentReadOnlyAlertAndCancel(message: "This database is read-only.")

        let notice = try XCTUnwrap(presenter.readOnlyNotice)
        XCTAssertEqual(notice.message, "This database is read-only.")

        notice.onAcknowledge()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_passwordAndCodeListsPreferExactHostAndKeepOtherEntriesSearchable() throws {
        for isCode in [false, true] {
            let (coordinator, presenter) = makeCoordinator()
            let key = SymmetricKey(size: .bits256)
            let entries = try [
                ("Sibling", "https://other.cvmd.com.ar"),
                ("Parent", "https://cvmd.com.ar"),
                ("Child", "https://child.vt.cvmd.com.ar"),
                ("No URL", ""),
                ("Exact", "https://vt.cvmd.com.ar/login"),
                ("Additional URL", "https://unrelated.example"),
            ].map { title, url in
                KPEntry(
                    title: title,
                    username: "user",
                    password: try EncryptedValue.encrypt("secret", using: key),
                    url: url,
                    customFields: title == "Additional URL" ? ["KP2A_URL_1": "https://vt.cvmd.com.ar"] : [:],
                    totpConfig: TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key))
                )
            }
            coordinator.serviceIdentifiers = ["vt.cvmd.com.ar", "cvmd.com.ar"].map {
                ASCredentialServiceIdentifier(identifier: $0, type: .domain)
            }
            seedUnlockedVaultState(coordinator, entries: entries, sessionKey: key)

            if isCode {
                coordinator.presentOTCMatchesOrFinish()
            } else {
                coordinator.presentPasswordMatchesOrFinish()
            }

            let picker = try XCTUnwrap(presenter.searchView)
            XCTAssertEqual(picker.entries.map(\.title), ["Exact", "Additional URL"])
            XCTAssertTrue(picker.possibleEntries.isEmpty)
            XCTAssertEqual(picker.searchEntries.map(\.id), entries.map(\.id))
            XCTAssertNil(presenter.completedCredential)
            XCTAssertNil(presenter.completedOneTimeCode)

            picker.onSelect(entries[3])
            if isCode {
                XCTAssertEqual(presenter.completedOneTimeCode?.count, 6)
            } else {
                XCTAssertEqual(presenter.completedCredential?.password, "secret")
            }
            assertCleanedUp(coordinator)
        }
    }

    func test_passwordAndCodeListsFallBackToPossibleHostsOnlyWhenExactIsMissing() throws {
        for isCode in [false, true] {
            let (coordinator, presenter) = makeCoordinator()
            let key = SymmetricKey(size: .bits256)
            let sibling = KPEntry(
                title: "Sibling", username: "user",
                password: try EncryptedValue.encrypt("secret", using: key),
                url: "https://other.cvmd.com.ar",
                totpConfig: TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key))
            )
            let unrelated = KPEntry(title: "Unrelated", url: "https://unrelated.example")
            coordinator.serviceIdentifiers = ["vt.cvmd.com.ar", "cvmd.com.ar"].map {
                ASCredentialServiceIdentifier(identifier: $0, type: .domain)
            }
            seedUnlockedVaultState(coordinator, entries: [sibling, unrelated], sessionKey: key)

            if isCode {
                coordinator.presentOTCMatchesOrFinish()
            } else {
                coordinator.presentPasswordMatchesOrFinish()
            }

            let picker = try XCTUnwrap(presenter.searchView)
            XCTAssertTrue(picker.entries.isEmpty)
            XCTAssertEqual(picker.possibleEntries.map(\.id), [sibling.id])
            if isCode { XCTAssertNil(picker.urlAddition) }
            XCTAssertNil(presenter.completedCredential)
            XCTAssertNil(presenter.completedOneTimeCode)
            picker.onSelectPossible(sibling)
            if isCode {
                XCTAssertEqual(presenter.completedOneTimeCode?.count, 6)
            } else {
                XCTAssertEqual(presenter.completedCredential?.user, "user")
            }
            assertCleanedUp(coordinator)
        }
    }

    func test_passwordAndCodeListsWithoutServiceIdentifiersOfferFullCorpus() throws {
        for isCode in [false, true] {
            for identifiers in [
                [],
                [ASCredentialServiceIdentifier(identifier: "", type: .domain)],
                [ASCredentialServiceIdentifier(identifier: "", type: .URL)],
                [ASCredentialServiceIdentifier(identifier: "not a url", type: .URL)],
            ] {
                let (coordinator, presenter) = makeCoordinator()
                let key = SymmetricKey(size: .bits256)
                let entry = KPEntry(
                    title: "No URL", username: "user",
                    password: try EncryptedValue.encrypt("secret", using: key),
                    totpConfig: TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key))
                )
                seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: key)
                coordinator.serviceIdentifiers = identifiers
                if isCode {
                    coordinator.presentOTCMatchesOrFinish()
                } else {
                    coordinator.presentPasswordMatchesOrFinish()
                }
                let picker = try XCTUnwrap(presenter.searchView)
                XCTAssertEqual(picker.entries.map(\.id), [entry.id])
                XCTAssertTrue(picker.possibleEntries.isEmpty)
                picker.onCancel()
                assertCleanedUp(coordinator)
            }
        }
    }

    func test_possibleMatchesStartSeparatedButKeepFullSearchCorpus() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = [
            KPEntry(
                title: "Sibling",
                username: "sibling",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://tro.sitio.com/login"
            ),
            KPEntry(
                title: "Unrelated",
                username: "other",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://other.example"
            )
        ]

        coordinator.serviceIdentifiers = [
            ASCredentialServiceIdentifier(identifier: "https://acs.sitio.com", type: .URL)
        ]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertTrue(searchView.entries.isEmpty)
        XCTAssertEqual(searchView.possibleEntries.map(\.title), ["Sibling"])
        XCTAssertEqual(searchView.searchEntries.count, 2)
        XCTAssertEqual(searchView.initialSearchText, "")
    }

    func test_appIdentifier_isNotOfferedWebsitesSharingItsReverseDNSSuffix() throws {
        guard #available(iOS 26.2, macOS 26.2, *) else {
            throw XCTSkip("App service identifiers require iOS 26.2 / macOS 26.2")
        }
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = [
            KPEntry(
                title: "Website",
                username: "web",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://mybank.app"
            ),
            KPEntry(
                title: "Login",
                username: "login",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://login.mybank.app"
            )
        ]

        coordinator.serviceIdentifiers = [
            ASCredentialServiceIdentifier(identifier: "A1B2C3D4E5.com.mybank.app", type: .app, displayName: "MyBank")
        ]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertTrue(searchView.possibleEntries.isEmpty)
        XCTAssertEqual(searchView.entries.count, 2, "No match narrows the list, so every entry stays listed")
        XCTAssertEqual(searchView.initialSearchText, "")
    }

    func test_relatedHostsArePossibleAndFuzzyCandidatesRequireExpandedSearch() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = [
            KPEntry(
                title: "acs.sitio.com legacy",
                username: "fuzzy",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://unrelated.example"
            ),
            KPEntry(
                title: "Sibling One",
                username: "one",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://one.sitio.com"
            ),
            KPEntry(
                title: "Sibling Two",
                username: "two",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://two.sitio.com"
            )
        ]

        coordinator.serviceIdentifiers = [
            ASCredentialServiceIdentifier(identifier: "https://acs.sitio.com", type: .URL)
        ]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertTrue(searchView.entries.isEmpty, "Broad fuzzy matches must not be exact results")
        XCTAssertEqual(searchView.possibleEntries.map(\.title), ["Sibling One", "Sibling Two"])
        XCTAssertEqual(searchView.searchEntries.count, 3)
    }

    func test_cleanup_runsOnExtensionConfigurationCancellation() {
        let (coordinator, presenter) = makeCoordinator()
        seedUnlockedVaultState(coordinator)

        coordinator.prepareInterfaceForExtensionConfiguration()

        XCTAssertEqual(presenter.cancelledError?.code, .failed)
        assertCleanedUp(coordinator)
    }

    func test_cleanup_runsOnOneTimeCodeCompletion() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "TOTP Entry",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey)
            )
        )

        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        coordinator.completeOTCRequest(with: entry)

        let code = try XCTUnwrap(presenter.completedOneTimeCode)
        XCTAssertEqual(code.count, 6)
        XCTAssertNotEqual(code, "------")
        assertCleanedUp(coordinator)
    }

    // MARK: - One-time-code list requests (issue #20)

    /// A verification-code field's key icon is a request to choose. A lone
    /// host match used to be turned into a code straight away, so a second
    /// account on the same site was unreachable (#132).
    func test_otcList_singleMatch_presentsPickerInsteadOfFilling() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let matching = try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey)
        let other = try makeTOTPEntry(title: "Example", url: "https://example.com", sessionKey: sessionKey)

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        XCTAssertTrue(coordinator.hasPendingOTCListRequest, "List request must be recorded for post-unlock handling")
        seedUnlockedVaultState(coordinator, entries: [matching, other], sessionKey: sessionKey)

        coordinator.presentOTCMatchesOrFinish()

        XCTAssertNil(presenter.completedOneTimeCode, "A list request must not answer itself with a code")
        let searchView = try XCTUnwrap(presenter.searchView, "The lone host match is offered, not filled")
        XCTAssertEqual(searchView.entries.map(\.title), ["GitHub"])
        XCTAssertEqual(
            searchView.searchEntries.map(\.title).sorted(),
            ["Example", "GitHub"],
            "The rest of the TOTP corpus stays reachable through search"
        )

        searchView.onSelect(matching)

        let code = try XCTUnwrap(presenter.completedOneTimeCode, "Picking the entry produces its code")
        XCTAssertEqual(code.count, 6)
        XCTAssertNotEqual(code, "------")
        assertCleanedUp(coordinator)
    }

    func test_otcList_singleMatch_cancellingThePickerCompletesNoCode() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let matching = try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey)

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        seedUnlockedVaultState(coordinator, entries: [matching], sessionKey: sessionKey)

        coordinator.presentOTCMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        searchView.onCancel()

        XCTAssertNil(presenter.completedOneTimeCode, "Cancelling must complete no code")
        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_otcList_nestedSubdomainIdentifiers_offerOnlyMostSpecificHostWithoutFilling() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let specific = try makeTOTPEntry(title: "Specific", url: "https://vt.example.com/login", sessionKey: sessionKey)
        let root = try makeTOTPEntry(title: "Root", url: "https://example.com/login", sessionKey: sessionKey)

        coordinator.prepareOneTimeCodeCredentialList(for: [
            ASCredentialServiceIdentifier(identifier: "vt.example.com", type: .domain),
            ASCredentialServiceIdentifier(identifier: "example.com", type: .domain),
        ])
        seedUnlockedVaultState(coordinator, entries: [root, specific], sessionKey: sessionKey)

        coordinator.presentOTCMatchesOrFinish()

        XCTAssertNil(presenter.completedOneTimeCode, "A list request must not answer itself with a code")
        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertEqual(
            searchView.entries.map(\.title),
            ["Specific"],
            "A parent-domain identifier must not widen an exact-host result"
        )

        searchView.onSelect(specific)

        XCTAssertNotNil(presenter.completedOneTimeCode)
        assertCleanedUp(coordinator)
    }

    func testTextInsertionOffersCodesAfterRealUnlockAndCleansUpAfterSelection() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let picker = try await unlockTextInsertionFixture(coordinator, presenter)

        XCTAssertTrue(coordinator.hasPendingTextInsertion)
        XCTAssertTrue(coordinator.serviceIdentifiers.isEmpty)
        XCTAssertEqual(picker.entries.map(\.title), ["TOTP Login"])
        XCTAssertNil(picker.onCreateEntry)
        XCTAssertNil(picker.urlAddition)
        XCTAssertNil(presenter.completedCredential)
        XCTAssertNil(presenter.completedOneTimeCode)
        XCTAssertEqual(SettingsService.successfulAutoFillCount, 0)
        picker.onSelect(try XCTUnwrap(picker.entries.first))
        XCTAssertNil(presenter.completedOneTimeCode)
        XCTAssertEqual(presenter.insertedText?.count, 6)
        XCTAssertNotEqual(presenter.insertedText, "------")
        XCTAssertEqual(SettingsService.successfulAutoFillCount, 1)
        picker.onSelect(try XCTUnwrap(picker.entries.first))
        XCTAssertEqual(SettingsService.successfulAutoFillCount, 1)
        assertCleanedUp(coordinator)
    }

    func testTextInsertionCancelAfterUnlockCleansUpWithoutReturningCode() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let picker = try await unlockTextInsertionFixture(coordinator, presenter)
        picker.onCancel()
        XCTAssertNil(presenter.completedCredential)
        XCTAssertNil(presenter.completedOneTimeCode)
        XCTAssertNil(presenter.insertedText)
        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        XCTAssertEqual(SettingsService.successfulAutoFillCount, 0)
        assertCleanedUp(coordinator)
    }

    func testTextInsertionWithoutCodesKeepsDatabaseSwitchingAvailable() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try seedResolvableDefaultDatabase()
        let databaseB = try makeRegisteredDatabase(named: "text-insertion-codes.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXTestFixture.test.parse(in: Bundle(for: Self.self), sessionKey: sessionKey)
        let passwordEntry = KPEntry(
            title: "Password Only",
            password: try EncryptedValue.encrypt("password", using: sessionKey)
        )
        let dataWithoutCodes = try KDBXWriter.write(
            rootGroup: KPGroup(name: "Passwords", entries: [passwordEntry]),
            meta: parsed.meta,
            compositeKey: parsed.compositeKey,
            header: parsed.header,
            sessionKey: sessionKey
        )
        try seedDatabaseBytes(dataWithoutCodes, for: databaseA)
        try seedDatabaseBytes(KDBXTestFixture.kitchenSink.data(in: Bundle(for: Self.self)), for: databaseB)
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        coordinator.persistLocalQuickUnlockKeys = { _, _, _ in true }
        coordinator.prepareTextInsertion()
        let emptyPicker = try await unlockPreparedRequestAndPresentSearch(coordinator, presenter)

        XCTAssertEqual(coordinator.parsedEntries.map(\.title), ["Password Only"])
        XCTAssertTrue(emptyPicker.entries.isEmpty)
        XCTAssertNil(presenter.cancelledError)
        XCTAssertNil(presenter.insertedText)
        XCTAssertTrue(coordinator.hasPendingTextInsertion)
        let switcher = try XCTUnwrap(emptyPicker.databaseSwitcher)
        switcher.onSwitch(databaseB, "")
        let prompt = try XCTUnwrap(presenter.unlockPrompt)
        presenter.searchView = nil
        let represented = expectation(description: "code picker presented after switching from a database without codes")
        presenter.onSearchViewPresented = { represented.fulfill() }
        prompt.onSubmitPassword("testpassword123")
        await fulfillment(of: [represented], timeout: 60)

        let picker = try XCTUnwrap(presenter.searchView)
        XCTAssertEqual(coordinator.activeDatabaseReference?.id, databaseB.id)
        XCTAssertEqual(picker.entries.map(\.title), ["TOTP Login"])
        picker.onSelect(try XCTUnwrap(picker.entries.first))
        XCTAssertEqual(presenter.insertedText?.count, 6)
        XCTAssertNil(presenter.completedOneTimeCode)
        XCTAssertEqual(SettingsService.successfulAutoFillCount, 1)
        assertCleanedUp(coordinator)
    }

    func testTextInsertionDefersAnOffScreenPickerUntilReactivation() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let oldPicker = try await unlockTextInsertionFixture(coordinator, presenter)
        presenter.searchView = nil
        presenter.isPresentationActive = false

        coordinator.presentTextInsertionPicker()
        oldPicker.onSelect(try XCTUnwrap(oldPicker.entries.first))
        oldPicker.onCancel()

        XCTAssertNil(presenter.searchView)
        XCTAssertNil(presenter.insertedText)
        XCTAssertNil(presenter.cancelledError)
        XCTAssertTrue(coordinator.hasPendingTextInsertion)
        XCTAssertNotNil(coordinator.sessionKey)

        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()
        let picker = try XCTUnwrap(presenter.searchView)
        picker.onSelect(try XCTUnwrap(picker.entries.first))

        XCTAssertEqual(presenter.insertedText?.count, 6)
        XCTAssertNil(presenter.completedOneTimeCode)
        assertCleanedUp(coordinator)
    }

    func testRepeatedTextInsertionIgnoresThePreviousRequestsPicker() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let oldPicker = try await unlockTextInsertionFixture(coordinator, presenter)
        presenter.searchView = nil
        presenter.isPresentationActive = false
        coordinator.prepareTextInsertion()

        oldPicker.onSelect(try XCTUnwrap(oldPicker.entries.first))
        oldPicker.onCancel()
        XCTAssertNil(presenter.insertedText)
        XCTAssertNil(presenter.cancelledError)
        XCTAssertTrue(coordinator.hasPendingTextInsertion)

        let picker = try await unlockPreparedRequestAndPresentSearch(coordinator, presenter)
        picker.onSelect(try XCTUnwrap(picker.entries.first))

        XCTAssertEqual(presenter.insertedText?.count, 6)
        XCTAssertNil(presenter.completedOneTimeCode)
        assertCleanedUp(coordinator)
    }

    func testTextInsertionSurvivesSuccessfulAndCancelledDatabaseSwitches() async throws {
        for switchSucceeds in [false, true] {
            let (coordinator, presenter) = makeCoordinator()
            let databaseB = try makeRegisteredDatabase(named: "text-insertion-b.kdbx")
            try seedDatabaseBytes(KDBXTestFixture.kitchenSink.data(in: Bundle(for: Self.self)), for: databaseB)
            let oldPicker = try await unlockTextInsertionFixture(coordinator, presenter)
            let databaseA = try XCTUnwrap(coordinator.activeDatabaseReference)
            let switcher = try XCTUnwrap(oldPicker.databaseSwitcher)
            switcher.onSwitch(databaseB, "TOTP")
            oldPicker.onSelect(try XCTUnwrap(oldPicker.entries.first))
            oldPicker.onCancel()
            XCTAssertNil(presenter.insertedText)
            XCTAssertNil(presenter.cancelledError)
            let prompt = try XCTUnwrap(presenter.unlockPrompt)
            presenter.searchView = nil

            if switchSucceeds {
                let represented = expectation(description: "text insertion re-presented after database unlock")
                presenter.onSearchViewPresented = { represented.fulfill() }
                prompt.onSubmitPassword("testpassword123")
                await fulfillment(of: [represented], timeout: 60)
            } else {
                prompt.onCancel()
            }

            let picker = try XCTUnwrap(presenter.searchView)
            XCTAssertTrue(coordinator.hasPendingTextInsertion)
            XCTAssertEqual(coordinator.activeDatabaseReference?.id, switchSucceeds ? databaseB.id : databaseA.id)
            XCTAssertEqual(picker.initialSearchText, "TOTP")
            XCTAssertEqual(picker.entries.map(\.title), ["TOTP Login"])
            XCTAssertNil(presenter.cancelledError)
            XCTAssertNil(presenter.completedCredential)
            XCTAssertNil(presenter.completedOneTimeCode)
            oldPicker.onSelect(try XCTUnwrap(oldPicker.entries.first))
            oldPicker.onCancel()
            XCTAssertNil(presenter.insertedText, "A callback from the previous presentation must not fill")
            XCTAssertNil(presenter.cancelledError)
            XCTAssertNotNil(coordinator.sessionKey)
            picker.onSelect(try XCTUnwrap(picker.entries.first))
            XCTAssertEqual(presenter.insertedText?.count, 6)
            XCTAssertNil(presenter.completedOneTimeCode)
            assertCleanedUp(coordinator)
        }
    }

    func testTextInsertionWithoutEnabledDatabaseCanBeCancelled() throws {
        let (coordinator, presenter) = makeCoordinator()
        coordinator.prepareTextInsertion()
        coordinator.presentationDidBecomeActive()
        XCTAssertNil(presenter.unlockPrompt)
        XCTAssertNil(presenter.searchView)
        try XCTUnwrap(presenter.noEnabledDatabasesState).onDismiss()
        XCTAssertNil(presenter.insertedText)
        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_otcList_keepsSubstringOnlyCandidatesInExpandedSearch() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        func totp() throws -> TOTPConfig {
            TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey))
        }
        let hostMatches = try ["GitHub", "GitHub Work"].map {
            KPEntry(title: $0, url: "https://github.com/login", totpConfig: try totp())
        }
        let substringOnly = KPEntry(title: "Old github.com account", url: "", totpConfig: try totp())

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        seedUnlockedVaultState(coordinator, entries: hostMatches + [substringOnly], sessionKey: sessionKey)

        coordinator.presentOTCMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView, "Two host matches should present the picker")
        XCTAssertEqual(
            Set(searchView.entries.map(\.title)),
            ["GitHub", "GitHub Work"]
        )
        XCTAssertTrue(searchView.possibleEntries.isEmpty)
        XCTAssertTrue(searchView.searchEntries.contains { $0.id == substringOnly.id })

        searchView.onSelect(hostMatches[0])

        XCTAssertNotNil(presenter.completedOneTimeCode)
        assertCleanedUp(coordinator)
    }

    func test_otcList_multipleMatches_presentsPickerAndCompletesOnSelection() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try ["GitHub", "GitHub Work"].map { title in
            KPEntry(
                title: title,
                url: "https://github.com/login",
                totpConfig: TOTPConfig(
                    secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey)
                )
            )
        }

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentOTCMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView, "Multiple matches should present the picker")
        XCTAssertEqual(searchView.entries.count, 2)
        XCTAssertEqual(searchView.initialSearchText, "")

        searchView.onSelect(entries[0])

        let code = try XCTUnwrap(presenter.completedOneTimeCode)
        XCTAssertEqual(code.count, 6)
        assertCleanedUp(coordinator)
    }

    func test_otcList_noMatches_keepsAllTOTPEntriesAvailableForExpandedSearch() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let totpEntry = KPEntry(
            title: "Example",
            url: "https://example.com",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey)
            )
        )
        let passwordOnlyEntry = KPEntry(
            title: "No TOTP",
            username: "user",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        seedUnlockedVaultState(coordinator, entries: [totpEntry, passwordOnlyEntry], sessionKey: sessionKey)

        coordinator.presentOTCMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertTrue(searchView.entries.isEmpty)
        XCTAssertTrue(searchView.possibleEntries.isEmpty)
        XCTAssertEqual(searchView.searchEntries.map(\.title), ["Example"], "Only TOTP-capable entries belong in expanded search")
        XCTAssertEqual(searchView.initialSearchText, "")

        searchView.onSelect(totpEntry)

        XCTAssertNotNil(presenter.completedOneTimeCode)
        assertCleanedUp(coordinator)
    }

    /// The picker narrows to the matches, but the rest of the TOTP corpus has
    /// to stay reachable behind "Show All Credentials" — which the view only
    /// offers when `searchEntries` is wider than what is listed.
    func test_otcList_multipleMatches_keepsUnrelatedTOTPEntriesInSearchCorpus() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let secret = try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey)
        let workMatch = KPEntry(
            title: "GitHub Work",
            url: "https://github.com",
            totpConfig: TOTPConfig(secret: secret)
        )
        let personalMatch = KPEntry(
            title: "GitHub Personal",
            url: "https://github.com",
            totpConfig: TOTPConfig(secret: secret)
        )
        let unrelated = KPEntry(
            title: "Bank",
            url: "https://bank.example",
            totpConfig: TOTPConfig(secret: secret)
        )

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        seedUnlockedVaultState(
            coordinator,
            entries: [workMatch, personalMatch, unrelated],
            sessionKey: sessionKey
        )

        coordinator.presentOTCMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView, "Multiple matches must present the picker")
        XCTAssertEqual(
            searchView.entries.map(\.title).sorted(),
            ["GitHub Personal", "GitHub Work"],
            "Only the matches belong in the listed set"
        )
        XCTAssertEqual(
            searchView.searchEntries.map(\.title).sorted(),
            ["Bank", "GitHub Personal", "GitHub Work"],
            "The unrelated TOTP entry must stay reachable through search and Show All"
        )
    }

    func test_otcList_noTOTPEntries_cancelsWithCredentialIdentityNotFound() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let passwordOnlyEntry = KPEntry(
            title: "No TOTP",
            username: "user",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        seedUnlockedVaultState(coordinator, entries: [passwordOnlyEntry], sessionKey: sessionKey)

        coordinator.presentOTCMatchesOrFinish()

        XCTAssertEqual(presenter.cancelledError?.code, .credentialIdentityNotFound)
        assertCleanedUp(coordinator)
    }

    func test_cleanup_runsOnPasskeyAssertionCompletion() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let privateKey = P256.Signing.PrivateKey()
        let entry = KPEntry(
            title: "Passkey Entry",
            url: "https://example.com",
            customFields: [
                PasskeyCredential.credentialIDKey: "dGVzdC1jcmVkZW50aWFsLWlk",
                PasskeyCredential.relyingPartyKey: "example.com",
                PasskeyCredential.usernameKey: "alice@example.com",
                PasskeyCredential.userHandleKey: "dXNlci1oYW5kbGU",
            ],
            passkeyPrivateKey: try EncryptedValue.encrypt(pemEncode(privateKey), using: sessionKey)
        )

        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        try coordinator.completePasskeyRequest(
            with: entry,
            relyingPartyID: "example.com",
            clientDataHash: Data(repeating: 7, count: 32)
        )

        let credential = try XCTUnwrap(presenter.completedAssertion)
        XCTAssertEqual(credential.relyingParty, "example.com")
        assertCleanedUp(coordinator)
    }

    func test_passkeyAssertion_refusesEntryForAnotherRelyingParty() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey)
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        try coordinator.completePasskeyRequest(
            with: entry,
            relyingPartyID: "attacker.example",
            clientDataHash: Data(repeating: 7, count: 32)
        )

        XCTAssertNil(presenter.completedAssertion)
        XCTAssertEqual(presenter.cancelledErrorCodes, [.failed])
    }

    // MARK: - Record-identifier resolution in the fill paths (slice 02)

    func test_passwordFill_resolvesCurrentFormatIdentifier() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        // Target the SECOND entry: without identifier resolution the two
        // matching entries would present a picker, so a direct completion
        // with this entry proves the tagged identifier resolved it.
        coordinator.targetRecordIdentifier = CredentialRecordIdentifier(
            databaseID: UUID(),
            entryID: entries[1].id
        ).encoded

        coordinator.presentPasswordMatchesOrFinish()

        let credential = try XCTUnwrap(presenter.completedCredential, "Tagged identifier should complete without a picker")
        XCTAssertEqual(credential.user, "worktocat")
        XCTAssertEqual(credential.password, "hunter3")
        XCTAssertNil(presenter.searchView, "A resolvable identifier must not fall back to the search view")
        assertCleanedUp(coordinator)
    }

    /// A suggestion published before its entry moved to another site names
    /// the right entry for the wrong site: the user picks instead.
    func test_passwordFill_identifierWhoseEntryNoLongerListsTheSiteOpensThePicker() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let moved = KPEntry(
            title: "Code host",
            username: "octocat",
            password: try EncryptedValue.encrypt("new-site-secret", using: sessionKey),
            url: "https://gitlab.com"
        )
        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [moved], sessionKey: sessionKey)
        coordinator.activeDatabaseReference = try seedResolvableDefaultDatabase()
        coordinator.targetRecordIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: moved.id).encoded

        coordinator.presentPasswordMatchesOrFinish()

        XCTAssertNil(presenter.completedCredential, "a suggestion for github.com must not fill an entry that now lists gitlab.com")
        XCTAssertNotNil(presenter.searchView)
    }

    func test_otcFill_identifierWhoseEntryNoLongerListsTheSiteOpensThePicker() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let moved = try makeTOTPEntry(title: "Code host", url: "https://gitlab.com", sessionKey: sessionKey)
        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [moved], sessionKey: sessionKey)
        coordinator.activeDatabaseReference = try seedResolvableDefaultDatabase()
        coordinator.hasPendingOTCRequest = true
        coordinator.targetRecordIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: moved.id).encoded

        coordinator.completeOTCRequestFromPending()

        XCTAssertNil(presenter.completedOneTimeCode, "a code suggestion for github.com must not answer with an entry that now lists gitlab.com")
        XCTAssertNotNil(presenter.searchView)
    }

    func test_passwordFill_resolvesLegacyIdentifier() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        // Pre-feature builds published bare entry UUIDs; those suggestions
        // must keep filling after the update.
        coordinator.targetRecordIdentifier = entries[1].id.uuidString

        coordinator.presentPasswordMatchesOrFinish()

        let credential = try XCTUnwrap(presenter.completedCredential, "Legacy identifier should complete without a picker")
        XCTAssertEqual(credential.user, "worktocat")
        XCTAssertEqual(credential.password, "hunter3")
        XCTAssertNil(presenter.searchView)
        assertCleanedUp(coordinator)
    }

    func test_passwordFill_unrecognizedIdentifierFallsBackToInteractivePath() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        coordinator.targetRecordIdentifier = "v9:garbage"

        // An unrecognized identifier is unattributable, so the whole store is
        // scheduled for a clear before the interactive fallback.
        let storeCleared = expectation(description: "clearStore scheduled")
        CredentialIdentityStoreManager.clearObserver = { storeCleared.fulfill() }

        coordinator.presentPasswordMatchesOrFinish()

        await fulfillment(of: [storeCleared], timeout: 1)
        XCTAssertNil(presenter.completedCredential, "A stale identifier must never complete directly")
        let searchView = try XCTUnwrap(presenter.searchView, "The interactive matching fallback must present — never a dead tap")
        XCTAssertEqual(searchView.entries.count, 2)
    }

    func test_passkeyLookup_resolvesTaggedRecordIdentifier() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        // Two passkey entries sharing relying party AND credential ID but
        // with different user handles: the fallback identity match would pick
        // the first, so an assertion carrying the second entry's user handle
        // proves `findEntry(byRecordIdentifier:)` resolved the tagged string.
        let firstKey = P256.Signing.PrivateKey()
        let secondKey = P256.Signing.PrivateKey()
        let firstHandle = Data("user-handle".utf8)
        let secondHandle = Data("user-handle-2".utf8)
        let firstEntry = try makePasskeyEntry(
            title: "Passkey One",
            userHandleBase64: firstHandle.base64EncodedString(),
            privateKey: firstKey,
            sessionKey: sessionKey
        )
        let secondEntry = try makePasskeyEntry(
            title: "Passkey Two",
            userHandleBase64: secondHandle.base64EncodedString(),
            privateKey: secondKey,
            sessionKey: sessionKey
        )

        seedUnlockedVaultState(coordinator, entries: [firstEntry, secondEntry], sessionKey: sessionKey)

        let request = makePasskeyRequest(
            recordIdentifier: CredentialRecordIdentifier(
                databaseID: UUID(),
                entryID: secondEntry.id
            ).encoded,
            userHandle: secondHandle
        )

        coordinator.completeInteractivePasskeyRequest(request)

        let credential = try XCTUnwrap(presenter.completedAssertion)
        XCTAssertEqual(credential.relyingParty, "example.com")
        XCTAssertEqual(
            credential.userHandle,
            secondHandle,
            "The tagged record identifier must select the second entry over the first ambient match"
        )
        assertCleanedUp(coordinator)
    }

    func test_otcPendingRequest_resolvesCurrentAndLegacyIdentifiers() async throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        // Current (tagged) identifier completes directly.
        let sessionKey = SymmetricKey(size: .bits256)
        let (taggedCoordinator, taggedPresenter) = makeCoordinator()
        let taggedEntries = [
            try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey),
            try makeTOTPEntry(title: "GitHub Work", sessionKey: sessionKey, digits: 8),
        ]
        taggedCoordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(taggedCoordinator, entries: taggedEntries, sessionKey: sessionKey)
        taggedCoordinator.hasPendingOTCRequest = true
        taggedCoordinator.targetRecordIdentifier = CredentialRecordIdentifier(
            databaseID: UUID(),
            entryID: taggedEntries[1].id
        ).encoded

        taggedCoordinator.completeOTCRequestFromPending()

        let taggedCode = try XCTUnwrap(taggedPresenter.completedOneTimeCode, "Tagged identifier should complete the OTC request")
        XCTAssertEqual(taggedCode.count, 8)
        XCTAssertNotEqual(taggedCode, "------")
        assertCleanedUp(taggedCoordinator)

        // Legacy (bare-UUID) identifier completes directly.
        let (legacyCoordinator, legacyPresenter) = makeCoordinator()
        let legacyEntries = [
            try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey),
            try makeTOTPEntry(title: "GitHub Work", sessionKey: sessionKey, digits: 8),
        ]
        legacyCoordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(legacyCoordinator, entries: legacyEntries, sessionKey: sessionKey)
        legacyCoordinator.hasPendingOTCRequest = true
        legacyCoordinator.targetRecordIdentifier = legacyEntries[1].id.uuidString

        legacyCoordinator.completeOTCRequestFromPending()

        let legacyCode = try XCTUnwrap(legacyPresenter.completedOneTimeCode, "Legacy identifier should complete the OTC request")
        XCTAssertEqual(legacyCode.count, 8)
        assertCleanedUp(legacyCoordinator)

        // Unrecognized identifier falls back to the interactive picker.
        let (staleCoordinator, stalePresenter) = makeCoordinator()
        let staleEntries = [
            try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey),
            try makeTOTPEntry(title: "GitHub Work", sessionKey: sessionKey),
        ]
        staleCoordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(staleCoordinator, entries: staleEntries, sessionKey: sessionKey)
        staleCoordinator.hasPendingOTCRequest = true
        staleCoordinator.targetRecordIdentifier = "v9:garbage"

        let storeCleared = expectation(description: "clearStore scheduled for the unattributable identifier")
        CredentialIdentityStoreManager.clearObserver = { storeCleared.fulfill() }

        staleCoordinator.completeOTCRequestFromPending()

        await fulfillment(of: [storeCleared], timeout: 1)
        XCTAssertNil(stalePresenter.completedOneTimeCode, "A stale identifier must not complete directly")
        let picker = try XCTUnwrap(stalePresenter.searchView, "The OTC picker fallback must present")
        XCTAssertEqual(picker.entries.count, 2)
    }

    // MARK: - Interactive request-to-database resolution (slice 03)

    func test_resolution_currentIdentifierPinsOwningDatabaseNotActivePointer() throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        let databaseB = try makeRegisteredDatabase(named: "b.kdbx")
        DatabaseListStore.activeAutoFillDatabaseID = databaseA.id

        let identifier = CredentialRecordIdentifier(databaseID: databaseB.id, entryID: UUID()).encoded
        coordinator.prepareInterfaceToProvideCredential(for: makePasswordIdentity(recordIdentifier: identifier))
        coordinator.presentationDidBecomeActive()

        let prompt = try XCTUnwrap(presenter.unlockPrompt, "The owning database's unlock prompt must be requested")
        XCTAssertEqual(prompt.databaseID, databaseB.id, "The prompt must name the database it unlocks")
        XCTAssertEqual(
            coordinator.activeDatabaseReference?.id,
            databaseB.id,
            "The request must pin the identifier's owning database, not the active pointer"
        )
        XCTAssertEqual(coordinator.targetRecordIdentifier, identifier, "A resolvable identifier must be preserved for the post-unlock lookup")
    }

    func test_resolution_legacyIdentifierPinsDefaultDatabase() throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        try makeRegisteredDatabase(named: "b.kdbx")
        DatabaseListStore.activeAutoFillDatabaseID = databaseA.id

        let identifier = UUID().uuidString
        coordinator.prepareInterfaceToProvideCredential(for: makePasswordIdentity(recordIdentifier: identifier))
        coordinator.presentationDidBecomeActive()

        XCTAssertNotNil(presenter.unlockPrompt)
        XCTAssertEqual(
            coordinator.activeDatabaseReference?.id,
            databaseA.id,
            "A legacy identifier carries no attribution and must pin the default database"
        )
        XCTAssertEqual(coordinator.targetRecordIdentifier, identifier, "Legacy identifiers still fill after unlock")
    }

    func test_resolution_unknownDatabaseRemovesItsIdentitiesAndFallsBackToDefault() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        DatabaseListStore.activeAutoFillDatabaseID = databaseA.id

        let unknownDatabaseID = UUID()
        let removalScheduled = expectation(description: "targeted removal scheduled for the unknown database")
        CredentialIdentityStoreManager.removeDatabaseObserver = { databaseID, _ in
            XCTAssertEqual(databaseID, unknownDatabaseID)
            removalScheduled.fulfill()
        }

        let identifier = CredentialRecordIdentifier(databaseID: unknownDatabaseID, entryID: UUID()).encoded
        coordinator.prepareInterfaceToProvideCredential(for: makePasswordIdentity(recordIdentifier: identifier))
        coordinator.presentationDidBecomeActive()

        await fulfillment(of: [removalScheduled], timeout: 1)
        XCTAssertNil(coordinator.targetRecordIdentifier, "The stale per-entry target must be dropped so post-unlock lookup can't dead-end")
        XCTAssertEqual(coordinator.activeDatabaseReference?.id, databaseA.id, "The request degrades to the default database")
        XCTAssertNotNil(presenter.unlockPrompt, "Never a dead tap — the fallback unlock prompt must present")
    }

    func test_resolution_corruptRegistryDoesNotRemoveIdentities() async throws {
        let (coordinator, presenter) = makeCoordinator()
        _ = try makeRegisteredDatabase(named: "registry-corrupt.kdbx")
        let url = AppGroupContainer.url.appendingPathComponent("database-list.json")
        try Data("{broken".utf8).write(to: url)
        let removal = expectation(description: "No identity removal")
        removal.isInverted = true
        CredentialIdentityStoreManager.removeDatabaseObserver = { _, _ in removal.fulfill() }
        let identifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        coordinator.prepareInterfaceToProvideCredential(for: makePasswordIdentity(recordIdentifier: identifier))
        coordinator.presentationDidBecomeActive()
        await fulfillment(of: [removal], timeout: 0.2)
        XCTAssertNotNil(presenter.unlockError)
        XCTAssertNil(presenter.noEnabledDatabasesState)
    }

    func test_resolution_disabledDatabaseTreatedAsUnknown() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        let databaseB = try makeRegisteredDatabase(named: "b.kdbx", autoFillEnabled: false)
        DatabaseListStore.activeAutoFillDatabaseID = databaseA.id

        let removalScheduled = expectation(description: "targeted removal scheduled for the disabled database")
        CredentialIdentityStoreManager.removeDatabaseObserver = { databaseID, _ in
            XCTAssertEqual(databaseID, databaseB.id)
            removalScheduled.fulfill()
        }

        let identifier = CredentialRecordIdentifier(databaseID: databaseB.id, entryID: UUID()).encoded
        coordinator.prepareInterfaceToProvideCredential(for: makePasswordIdentity(recordIdentifier: identifier))
        coordinator.presentationDidBecomeActive()

        await fulfillment(of: [removalScheduled], timeout: 1)
        XCTAssertNil(coordinator.targetRecordIdentifier)
        XCTAssertEqual(coordinator.activeDatabaseReference?.id, databaseA.id)
        XCTAssertNotNil(presenter.unlockPrompt)
    }

    func test_resolution_unrecognizedIdentifierClearsStoreAndFallsBack() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        DatabaseListStore.activeAutoFillDatabaseID = databaseA.id

        let storeCleared = expectation(description: "clearStore scheduled for the unattributable identifier")
        CredentialIdentityStoreManager.clearObserver = { storeCleared.fulfill() }

        coordinator.prepareInterfaceToProvideCredential(for: makePasswordIdentity(recordIdentifier: "v9:garbage"))
        coordinator.presentationDidBecomeActive()

        await fulfillment(of: [storeCleared], timeout: 1)
        XCTAssertNil(coordinator.targetRecordIdentifier)
        XCTAssertEqual(coordinator.activeDatabaseReference?.id, databaseA.id)
        XCTAssertNotNil(presenter.unlockPrompt)
    }

    func test_resolution_staleIdentifierWithZeroEnabledDatabasesShowsEmptyState() async throws {
        let (coordinator, presenter) = makeCoordinator()

        let unknownDatabaseID = UUID()
        let removalScheduled = expectation(description: "targeted removal scheduled")
        CredentialIdentityStoreManager.removeDatabaseObserver = { _, _ in removalScheduled.fulfill() }

        let identifier = CredentialRecordIdentifier(databaseID: unknownDatabaseID, entryID: UUID()).encoded
        coordinator.prepareInterfaceToProvideCredential(for: makePasswordIdentity(recordIdentifier: identifier))
        coordinator.presentationDidBecomeActive()

        await fulfillment(of: [removalScheduled], timeout: 1)
        XCTAssertNil(presenter.unlockPrompt, "With no fallback database there is nothing to unlock")
        let emptyState = try XCTUnwrap(presenter.noEnabledDatabasesState, "The explanatory empty state must present instead")

        emptyState.onDismiss()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_manualListWithZeroEnabledDatabasesShowsEmptyState() throws {
        // Empty registry.
        let (emptyRegistryCoordinator, emptyRegistryPresenter) = makeCoordinator()
        emptyRegistryCoordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        emptyRegistryCoordinator.presentationDidBecomeActive()

        XCTAssertNil(emptyRegistryPresenter.unlockPrompt)
        XCTAssertNotNil(emptyRegistryPresenter.noEnabledDatabasesState, "An empty registry must present the empty state")

        // One registered but AutoFill-disabled database.
        let (disabledCoordinator, disabledPresenter) = makeCoordinator()
        let disabledReference = try makeRegisteredDatabase(named: "disabled.kdbx", autoFillEnabled: false)
        DatabaseListStore.markDatabaseOpened(id: disabledReference.id)

        disabledCoordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        disabledCoordinator.presentationDidBecomeActive()

        XCTAssertNil(disabledPresenter.unlockPrompt)
        XCTAssertNotNil(disabledPresenter.noEnabledDatabasesState, "A disabled database is treated as nonexistent")
    }

    func test_presentationDidBecomeActive_pendingNoEnabledDatabasesFlag_presentsEmptyState() {
        let (coordinator, presenter) = makeCoordinator()
        // The save-prepare path defers the empty state until the shell is on
        // screen; `presentationDidBecomeActive` must consume the flag.
        coordinator.pendingNoEnabledDatabasesPresentation = true

        coordinator.presentationDidBecomeActive()

        XCTAssertNotNil(presenter.noEnabledDatabasesState)
        XCTAssertNil(presenter.unlockPrompt)
        XCTAssertFalse(coordinator.pendingNoEnabledDatabasesPresentation, "The deferral flag must be consumed")
    }

    // MARK: - Entry missing after successful unlock (slice 03)

    func test_passwordFill_missingEntryRemovesThatIdentityAndFallsBackToSearch() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        let missingIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        coordinator.targetRecordIdentifier = missingIdentifier

        let identityRemoved = expectation(description: "exactly the stale identity removed")
        CredentialIdentityStoreManager.removeIdentityObserver = { recordIdentifier in
            XCTAssertEqual(recordIdentifier, missingIdentifier)
            identityRemoved.fulfill()
        }

        coordinator.presentPasswordMatchesOrFinish()

        await fulfillment(of: [identityRemoved], timeout: 1)
        XCTAssertNil(presenter.completedCredential)
        let searchView = try XCTUnwrap(presenter.searchView, "The search fallback must present after the stale-identity removal")
        XCTAssertEqual(searchView.entries.count, 2)
    }

    func test_passwordFill_missingLegacyEntryClearsStore() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        coordinator.targetRecordIdentifier = UUID().uuidString

        let storeCleared = expectation(description: "unattributable legacy identifier clears the store")
        CredentialIdentityStoreManager.clearObserver = { storeCleared.fulfill() }

        coordinator.presentPasswordMatchesOrFinish()

        await fulfillment(of: [storeCleared], timeout: 1)
        XCTAssertNil(presenter.completedCredential)
        XCTAssertNotNil(presenter.searchView, "The search fallback still presents")
    }

    func test_passwordFill_expiredEntryIsNotTreatedAsMissing() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let expiredEntry = KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login",
            expires: true,
            expiryTime: .distantPast
        )

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [expiredEntry], sessionKey: sessionKey)
        coordinator.targetRecordIdentifier = CredentialRecordIdentifier(
            databaseID: UUID(),
            entryID: expiredEntry.id
        ).encoded

        CredentialIdentityStoreManager.removeIdentityObserver = { _ in
            XCTFail("An existing-but-expired entry must not have its identity removed")
        }
        CredentialIdentityStoreManager.clearObserver = {
            XCTFail("An existing-but-expired entry must not clear the store")
        }

        coordinator.presentPasswordMatchesOrFinish()

        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertNil(presenter.completedCredential, "Expired entries are filtered from direct completion")
        let searchView = try XCTUnwrap(presenter.searchView, "The interactive fallback presents as before")
        XCTAssertTrue(searchView.entries.isEmpty)
        XCTAssertEqual(searchView.searchEntries.map(\.id), [expiredEntry.id])
    }

    func test_otcPending_missingEntryRemovesIdentityAndPresentsPicker() async throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = [
            try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey),
            try makeTOTPEntry(title: "GitHub Work", sessionKey: sessionKey),
        ]

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        coordinator.hasPendingOTCRequest = true
        let missingIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        coordinator.targetRecordIdentifier = missingIdentifier

        let identityRemoved = expectation(description: "stale OTC identity removed")
        CredentialIdentityStoreManager.removeIdentityObserver = { recordIdentifier in
            XCTAssertEqual(recordIdentifier, missingIdentifier)
            identityRemoved.fulfill()
        }

        coordinator.completeOTCRequestFromPending()

        await fulfillment(of: [identityRemoved], timeout: 1)
        XCTAssertNil(presenter.completedOneTimeCode)
        let picker = try XCTUnwrap(presenter.searchView, "The OTC picker fallback must present")
        XCTAssertEqual(picker.entries.count, 2)
        XCTAssertFalse(coordinator.hasPendingOTCRequest)
        XCTAssertTrue(
            coordinator.hasPendingOTCListRequest,
            "The by-identity request degrades into a list request so a switch can re-serve it"
        )
    }

    func test_interactivePasskey_missingEntryRemovesIdentityAndCancelsNotFound() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        // The unlocked vault holds no passkey entries at all, so the request's
        // identity cannot resolve by identifier or by ambient rp/credentialID.
        let passwordOnly = try makeTwoGitHubEntries(sessionKey: sessionKey)
        seedUnlockedVaultState(coordinator, entries: passwordOnly, sessionKey: sessionKey)

        let missingIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        let identityRemoved = expectation(description: "stale passkey identity removed")
        CredentialIdentityStoreManager.removeIdentityObserver = { recordIdentifier in
            XCTAssertEqual(recordIdentifier, missingIdentifier)
            identityRemoved.fulfill()
        }

        coordinator.completeInteractivePasskeyRequest(makePasskeyRequest(recordIdentifier: missingIdentifier))

        await fulfillment(of: [identityRemoved], timeout: 1)
        XCTAssertEqual(presenter.cancelledError?.code, .credentialIdentityNotFound)
        assertCleanedUp(coordinator)
    }

    func test_passkeySigningFailureAfterUnlock_showsTerminalNoticeNotUnlockRetry() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        var entry = try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey)
        entry.passkeyPrivateKey = try EncryptedValue.encrypt("not a PEM key", using: sessionKey)
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        coordinator.completeInteractivePasskeyRequest(
            makePasskeyRequest(recordIdentifier: CredentialRecordIdentifier(databaseID: UUID(), entryID: entry.id).encoded)
        )

        XCTAssertNil(presenter.unlockError, "Unlocking again cannot repair the stored key, so Try Again must not be offered")
        let failure = try XCTUnwrap(presenter.passkeySignInFailure)
        XCTAssertEqual(failure.message, PasskeyError.invalidPEM.errorDescription)
        XCTAssertNil(presenter.cancelledError, "The request stays open until the notice is acknowledged")

        failure.onAcknowledge()

        XCTAssertEqual(presenter.cancelledError?.code, .failed)
        XCTAssertNil(presenter.completedAssertion)
        assertCleanedUp(coordinator)
    }

    // MARK: - Silent-path resolution (slice 03)

    // `BiometricService.isAvailable` is false under simulator tests, so the
    // silent paths can never complete a fill here; resolution is asserted via
    // the scheduled cleanup observers plus the `.userInteractionRequired`
    // cancellation (the system then relaunches the extension interactively).

    func test_silentFill_staleIdentifierCleansUpAndCancelsUserInteractionRequired() async throws {
        SettingsService.quickAutoFillEnabled = true

        let unknownDatabaseID = UUID()
        let (unknownCoordinator, unknownPresenter) = makeCoordinator()
        let removalScheduled = expectation(description: "targeted removal scheduled")
        CredentialIdentityStoreManager.removeDatabaseObserver = { databaseID, _ in
            XCTAssertEqual(databaseID, unknownDatabaseID)
            removalScheduled.fulfill()
        }

        unknownCoordinator.provideCredentialWithoutUserInteraction(
            for: makePasswordIdentity(
                recordIdentifier: CredentialRecordIdentifier(databaseID: unknownDatabaseID, entryID: UUID()).encoded
            )
        )

        await fulfillment(of: [removalScheduled], timeout: 1)
        XCTAssertEqual(unknownPresenter.cancelledError?.code, .userInteractionRequired)
        assertCleanedUp(unknownCoordinator)

        CredentialIdentityStoreManager.removeDatabaseObserver = nil
        let (staleCoordinator, stalePresenter) = makeCoordinator()
        let storeCleared = expectation(description: "clearStore scheduled")
        CredentialIdentityStoreManager.clearObserver = { storeCleared.fulfill() }

        staleCoordinator.provideCredentialWithoutUserInteraction(
            for: makePasswordIdentity(recordIdentifier: "v9:garbage")
        )

        await fulfillment(of: [storeCleared], timeout: 1)
        XCTAssertEqual(stalePresenter.cancelledError?.code, .userInteractionRequired)
        assertCleanedUp(staleCoordinator)
    }

    func test_silentFill_zeroEnabledDatabasesCancelsUserInteractionRequired() async throws {
        SettingsService.quickAutoFillEnabled = true
        let (coordinator, presenter) = makeCoordinator()

        CredentialIdentityStoreManager.removeDatabaseObserver = { _, _ in
            XCTFail("An identifier-less request with no databases schedules no targeted removal")
        }
        CredentialIdentityStoreManager.clearObserver = {
            XCTFail("An identifier-less request with no databases must not clear the store")
        }
        CredentialIdentityStoreManager.removeIdentityObserver = { _ in
            XCTFail("An identifier-less request with no databases must not remove identities")
        }

        coordinator.provideCredentialWithoutUserInteraction(
            for: makePasswordIdentity(recordIdentifier: nil)
        )

        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(presenter.cancelledError?.code, .userInteractionRequired)
        XCTAssertNil(presenter.completedCredential, "The silent path must never fill without escalating first")
        assertCleanedUp(coordinator)
    }

    // MARK: - Database switcher: presence and source list (slice 06)

    func test_searchView_carriesSwitcherWithTwoEnabledDatabases() throws {
        let scenario = try makePresentedTwoDatabaseSearch()

        let searchView = try XCTUnwrap(scenario.presenter.searchView)
        let switcher = try XCTUnwrap(searchView.databaseSwitcher, "Two enabled databases must offer the switcher")
        XCTAssertEqual(switcher.databases.map(\.id), [scenario.databaseA.id, scenario.databaseB.id])
        XCTAssertEqual(switcher.currentDatabaseID, scenario.databaseA.id, "The open database carries the checkmark")
    }

    func test_searchView_omitsSwitcherWithSingleEnabledDatabase() throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "only.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: try makeTwoGitHubEntries(sessionKey: sessionKey), sessionKey: sessionKey)
        coordinator.activeDatabaseReference = databaseA

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertNil(searchView.databaseSwitcher, "A lone enabled database has nothing to switch to")
    }

    /// A lone host match is presented, not filled (#129): an interactive list
    /// request is the user asking to choose. The picker carries the switcher,
    /// so the second enabled database's entry is reachable too — which it was
    /// not while a single match completed the request outright.
    func test_singleStrictMatch_presentsPickerOfferingTheOtherEnabledDatabase() throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "single-match-a.kdbx")
        try makeRegisteredDatabase(named: "single-match-b.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)
        let onlyMatchInVaultA = KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [onlyMatchInVaultA], sessionKey: sessionKey)
        coordinator.activeDatabaseReference = databaseA

        coordinator.presentPasswordMatchesOrFinish()

        XCTAssertNil(
            presenter.completedCredential,
            "A lone host-level match must not be filled before the user selects it"
        )
        let searchView = try XCTUnwrap(presenter.searchView, "The lone match is offered in the picker")
        XCTAssertEqual(searchView.entries.map(\.title), ["GitHub"])
        XCTAssertNotNil(
            searchView.databaseSwitcher,
            "The picker carries the switcher, so the other enabled database stays reachable"
        )

        searchView.onSelect(onlyMatchInVaultA)

        let credential = try XCTUnwrap(presenter.completedCredential, "Selecting the match fills it")
        XCTAssertEqual(credential.user, "octocat")
        XCTAssertEqual(credential.password, "hunter2")
        assertCleanedUp(coordinator)
    }

    func test_strictMatchWithAdditionalBroadMatch_presentsPicker() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = [
            KPEntry(
                title: "GitHub",
                username: "octocat",
                password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
                url: "https://github.com/login"
            ),
            KPEntry(
                title: "github.com legacy",
                username: "legacy",
                password: try EncryptedValue.encrypt("hunter3", using: sessionKey),
                url: "https://unrelated.example"
            ),
        ]

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()

        XCTAssertNil(presenter.completedCredential, "A broad match must prevent zero-interaction completion")
        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertEqual(searchView.entries.map(\.title), ["GitHub"])
        searchView.onCancel()
        assertCleanedUp(coordinator)
    }

    // MARK: - Interactive list requests never fill on their own (issue #129)

    // The key icon in the iOS AutoFill bar arrives as `prepareCredentialList`,
    // with no credential identity: the user is asking to choose. These pin the
    // ways that request has to stay a choice. The suggestion tap keeps its
    // direct fill through the by-identity path above.

    /// The lone match is offered, and the rest of the vault stays searchable,
    /// so a user whose wanted entry does not match the site can still find it.
    func test_interactiveList_singleMatch_presentsPickerAndKeepsTheVaultSearchable() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeGitHubEntryAndUnrelatedEntry(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()

        XCTAssertNil(presenter.completedCredential, "The key icon must not fill anything on its own")
        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertEqual(searchView.entries.map(\.title), ["GitHub"], "The host match is listed")
        XCTAssertEqual(
            searchView.searchEntries.map(\.title).sorted(),
            ["GitHub", "Unrelated"],
            "The whole fillable corpus stays reachable through search"
        )
        XCTAssertEqual(searchView.initialSearchText, "", "A match must not pre-filter the search field")
        searchView.onCancel()
    }

    /// Selecting an entry the site never matched fills that entry — the point
    /// of opening the picker instead of filling the suggestion.
    func test_interactiveList_selectingANonMatchingEntryFillsThatEntry() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeGitHubEntryAndUnrelatedEntry(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()
        let searchView = try XCTUnwrap(presenter.searchView)
        let unrelated = try XCTUnwrap(searchView.searchEntries.first { $0.title == "Unrelated" })
        searchView.onSelect(unrelated)

        let credential = try XCTUnwrap(presenter.completedCredential)
        XCTAssertEqual(credential.user, "someone")
        XCTAssertEqual(credential.password, "hunter4")
        assertCleanedUp(coordinator)
    }

    /// Cancelling the picker leaves the form untouched: the request ends with
    /// no credential at all, not with the match that would have been filled.
    func test_interactiveList_singleMatch_cancelCompletesNoCredential() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeGitHubEntryAndUnrelatedEntry(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()
        let searchView = try XCTUnwrap(presenter.searchView)
        searchView.onCancel()

        XCTAssertNil(presenter.completedCredential, "Cancelling must fill nothing")
        assertCleanedUp(coordinator)
    }

    func test_interactiveList_noMatches_keepsFullCorpusAvailableWithoutFilling() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let unrelated = KPEntry(
            title: "Unrelated",
            username: "someone",
            password: try EncryptedValue.encrypt("hunter4", using: sessionKey),
            url: "https://unrelated.example"
        )

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [unrelated], sessionKey: sessionKey)

        coordinator.presentPasswordMatchesOrFinish()

        XCTAssertNil(presenter.completedCredential)
        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertTrue(searchView.entries.isEmpty)
        XCTAssertEqual(searchView.searchEntries.map(\.title), ["Unrelated"])
        XCTAssertEqual(searchView.initialSearchText, "")
        searchView.onCancel()
    }

    // The key icon's list request is not the only caller that reaches the
    // matching code below the by-identity branch, so the two others are pinned
    // in the shape that changed: exactly one strict match, which used to be
    // filled outright. Both already had multi-match coverage, which never
    // reached the shortcut.

    /// A suggestion whose entry is gone falls through the by-identity branch.
    /// With one entry left for the site, that lone match used to be filled —
    /// silently substituting a credential for the one the user tapped. It is
    /// offered in the picker now.
    func test_staleSuggestion_singleRemainingMatch_presentsPickerInsteadOfFilling() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeGitHubEntryAndUnrelatedEntry(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        let missingIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        coordinator.targetRecordIdentifier = missingIdentifier

        let identityRemoved = expectation(description: "the stale identity is removed")
        CredentialIdentityStoreManager.removeIdentityObserver = { recordIdentifier in
            XCTAssertEqual(recordIdentifier, missingIdentifier)
            identityRemoved.fulfill()
        }

        coordinator.presentPasswordMatchesOrFinish()

        await fulfillment(of: [identityRemoved], timeout: 1)
        XCTAssertNil(
            presenter.completedCredential,
            "A stale suggestion must not be answered with whichever entry happens to be left"
        )
        let searchView = try XCTUnwrap(presenter.searchView, "The lone remaining match is offered instead")
        XCTAssertEqual(searchView.entries.map(\.title), ["GitHub"])
        searchView.onCancel()
    }

    /// `presentPasskeyList` hands a site with no matching passkey to the
    /// password flow. A single password match there used to fill on its own,
    /// so a passkey-capable site could answer a key-icon tap without a picker.
    func test_passkeyListFallback_singlePasswordMatch_presentsPickerInsteadOfFilling() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeGitHubEntryAndUnrelatedEntry(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasskeyList(matches: [], expiredMatches: []) { _ in
            XCTFail("Nothing to select: there are no passkey matches")
        }

        XCTAssertNil(presenter.completedCredential, "The fallback must not fill the lone password match")
        let searchView = try XCTUnwrap(presenter.searchView, "The password picker must present instead")
        XCTAssertEqual(searchView.entries.map(\.title), ["GitHub"])
        searchView.onCancel()
    }

    private func makeGitHubEntryAndUnrelatedEntry(sessionKey: SymmetricKey) throws -> [KPEntry] {
        [
            KPEntry(
                title: "GitHub",
                username: "octocat",
                password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
                url: "https://github.com/login"
            ),
            KPEntry(
                title: "Unrelated",
                username: "someone",
                password: try EncryptedValue.encrypt("hunter4", using: sessionKey),
                url: "https://unrelated.example"
            ),
        ]
    }

    func test_searchView_switcherNeverListsDisabledDatabases() throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        try makeRegisteredDatabase(named: "b.kdbx", autoFillEnabled: false)
        let databaseC = try makeRegisteredDatabase(named: "c.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: try makeTwoGitHubEntries(sessionKey: sessionKey), sessionKey: sessionKey)
        coordinator.activeDatabaseReference = databaseA

        coordinator.presentPasswordMatchesOrFinish()

        let switcher = try XCTUnwrap(presenter.searchView?.databaseSwitcher)
        XCTAssertEqual(
            Set(switcher.databases.map(\.id)),
            [databaseA.id, databaseC.id],
            "Disabled databases never appear in the switcher's source list"
        )

        DatabaseListStore.setAutoFillEnabled(false, for: databaseC)
        presenter.searchView = nil
        coordinator.presentPasswordMatchesOrFinish()

        let representedSearchView = try XCTUnwrap(presenter.searchView)
        XCTAssertNil(representedSearchView.databaseSwitcher, "One enabled database left — the switcher disappears")
    }

    func test_byIdentityExpiredConfirmations_carryNoSwitcher() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        try makeRegisteredDatabase(named: "b.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)

        // OTC by-identity expired confirmation: single specific credential,
        // pending request already consumed — no switcher even though two
        // databases are enabled.
        let (otcCoordinator, otcPresenter) = makeCoordinator()
        let expiredTOTP = try makeTOTPEntry(title: "Expired TOTP", sessionKey: sessionKey, expired: true)
        otcCoordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(otcCoordinator, entries: [expiredTOTP], sessionKey: sessionKey)
        otcCoordinator.activeDatabaseReference = databaseA
        otcCoordinator.hasPendingOTCRequest = true
        otcCoordinator.targetRecordIdentifier = CredentialRecordIdentifier(
            databaseID: databaseA.id,
            entryID: expiredTOTP.id
        ).encoded

        otcCoordinator.completeOTCRequestFromPending()

        let otcConfirmation = try XCTUnwrap(otcPresenter.searchView, "The expired-entry confirmation must present")
        XCTAssertEqual(otcConfirmation.entries.map(\.id), [expiredTOTP.id])
        XCTAssertNil(otcConfirmation.databaseSwitcher, "By-identity expired confirmations carry no switcher")

        // Passkey by-identity expired confirmation: same contract.
        let (passkeyCoordinator, passkeyPresenter) = makeCoordinator()
        let privateKey = P256.Signing.PrivateKey()
        let expiredPasskey = try makePasskeyEntry(privateKey: privateKey, sessionKey: sessionKey, expired: true)
        seedUnlockedVaultState(passkeyCoordinator, entries: [expiredPasskey], sessionKey: sessionKey)
        passkeyCoordinator.activeDatabaseReference = databaseA

        passkeyCoordinator.completeInteractivePasskeyRequest(
            makePasskeyRequest(
                recordIdentifier: CredentialRecordIdentifier(
                    databaseID: databaseA.id,
                    entryID: expiredPasskey.id
                ).encoded
            )
        )

        let passkeyConfirmation = try XCTUnwrap(passkeyPresenter.searchView)
        XCTAssertEqual(passkeyConfirmation.entries.map(\.id), [expiredPasskey.id])
        XCTAssertNil(passkeyConfirmation.databaseSwitcher)
    }

    // MARK: - Database switcher: switch flow (slice 06)

    func test_switch_presentsUnlockPromptPinnedToTargetAndRetainsPreviousVault() throws {
        let scenario = try makePresentedTwoDatabaseSearch()
        let switcher = try XCTUnwrap(scenario.presenter.searchView?.databaseSwitcher)
        let target = try XCTUnwrap(switcher.databases.first { $0.id == scenario.databaseB.id })

        let oldPicker = try XCTUnwrap(scenario.presenter.searchView)
        let oldEntry = try XCTUnwrap(oldPicker.searchEntries.first)
        switcher.onSwitch(target, "typed")
        oldPicker.onSelect(oldEntry)
        oldPicker.onSelectPossible(oldEntry)
        oldPicker.onCancel()
        switcher.onSwitch(scenario.databaseA, "obsolete")
        XCTAssertNil(scenario.presenter.completedCredential)
        XCTAssertNil(scenario.presenter.cancelledError)

        XCTAssertNotNil(scenario.presenter.unlockPrompt, "The switched-to database's unlock prompt must present")
        XCTAssertEqual(scenario.coordinator.activeDatabaseReference?.id, scenario.databaseB.id)
        XCTAssertEqual(scenario.coordinator.pendingSwitchPreviousDatabaseReference?.id, scenario.databaseA.id)
        XCTAssertEqual(scenario.coordinator.pendingSwitchSearchText, "typed")
        XCTAssertNotNil(scenario.coordinator.sessionKey, "The previous vault stays live while the switch unlock is pending")
        XCTAssertEqual(scenario.coordinator.parsedEntries.count, 2, "The previous vault's entries remain restorable")
    }

    func test_switch_toCurrentDatabaseIsIgnored() throws {
        let scenario = try makePresentedTwoDatabaseSearch()
        scenario.presenter.unlockPrompt = nil

        scenario.coordinator.switchDatabase(to: scenario.databaseA, currentSearchText: "typed")

        XCTAssertNil(scenario.presenter.unlockPrompt, "Switching to the open database is a no-op")
        XCTAssertNil(scenario.coordinator.pendingSwitchSearchText)
        XCTAssertNil(scenario.coordinator.pendingSwitchPreviousDatabaseReference)
        XCTAssertEqual(scenario.coordinator.activeDatabaseReference?.id, scenario.databaseA.id)
        XCTAssertNotNil(scenario.coordinator.sessionKey)
    }

    func test_switch_toDatabaseDisabledSinceListingRepresentsCurrentSearch() throws {
        let scenario = try makePresentedTwoDatabaseSearch()
        let switcher = try XCTUnwrap(scenario.presenter.searchView?.databaseSwitcher)
        let target = try XCTUnwrap(switcher.databases.first { $0.id == scenario.databaseB.id })

        // The main app disabled the target between building the switcher and
        // the tap (cross-process): the shell has already dismissed the search
        // view, so the coordinator must re-present rather than dead-end.
        DatabaseListStore.setAutoFillEnabled(false, for: scenario.databaseB)
        scenario.presenter.searchView = nil

        switcher.onSwitch(target, "")

        XCTAssertNil(scenario.presenter.unlockPrompt, "No unlock for a no-longer-eligible target")
        XCTAssertEqual(scenario.coordinator.activeDatabaseReference?.id, scenario.databaseA.id)
        XCTAssertNil(scenario.coordinator.pendingSwitchPreviousDatabaseReference)
        XCTAssertNil(scenario.coordinator.pendingSwitchSearchText, "The stash is consumed by the re-presentation")
        let representedSearchView = try XCTUnwrap(scenario.presenter.searchView, "The current database's search re-presents")
        XCTAssertEqual(representedSearchView.entries.count, 2)
        XCTAssertNil(representedSearchView.databaseSwitcher, "Only one enabled database remains")
    }

    func test_switchUnlockSuccess_retargetsSessionAndDefault() async throws {
        // A service identifier matching nothing in either vault keeps both
        // databases' flows on the search view.
        let scenario = try makePresentedTwoDatabaseSearch(
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)
        )
        let switcher = try XCTUnwrap(scenario.presenter.searchView?.databaseSwitcher)
        let target = try XCTUnwrap(switcher.databases.first { $0.id == scenario.databaseB.id })

        // Give the switched-to database real KDBX bytes.
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: scenario.databaseB)

        switcher.onSwitch(target, "git")
        let prompt = try XCTUnwrap(scenario.presenter.unlockPrompt)

        scenario.presenter.searchView = nil
        let searchRepresented = expectation(description: "the new database's search presented")
        scenario.presenter.onSearchViewPresented = { searchRepresented.fulfill() }
        scenario.presenter.onUnlockErrorPresented = {
            XCTFail("Unlocking the fixture must succeed: \(scenario.presenter.unlockError?.message ?? "unknown error")")
        }

        prompt.onSubmitPassword("testpassword123")
        await fulfillment(of: [searchRepresented], timeout: 60)

        let searchView = try XCTUnwrap(scenario.presenter.searchView)
        XCTAssertFalse(searchView.searchEntries.isEmpty, "The re-presented search contains the new database's entries")
        XCTAssertFalse(
            searchView.searchEntries.map(\.title).contains("GitHub Work"),
            "The previous database's seeded entries must have been replaced by the fixture's"
        )
        XCTAssertEqual(searchView.initialSearchText, "git", "The typed search text survives the switch")

        XCTAssertEqual(scenario.coordinator.activeDatabaseReference?.id, scenario.databaseB.id)
        XCTAssertNil(scenario.coordinator.pendingSwitchPreviousDatabaseReference, "A successful unlock commits the switch")
        XCTAssertNil(scenario.coordinator.pendingSwitchSearchText)

        // Retarget contract: in-session save/passkey registration read
        // `activeDatabaseReference`, and the next launch's identifier-less
        // flows resolve `defaultAutoFillDatabase` — all now point at B.
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, scenario.databaseB.id)
        XCTAssertNotNil(
            DatabaseListStore.databases.first { $0.id == scenario.databaseB.id }?.lastOpenedAt,
            "The switched-to database records the unlock"
        )
        XCTAssertEqual(DatabaseListStore.defaultAutoFillDatabase?.id, scenario.databaseB.id)
    }

    func test_switchDuringOTCList_reRunsOTCPickerAfterUnlock() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "a.kdbx")
        let databaseB = try makeRegisteredDatabase(named: "b.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)
        let totpEntries = [
            try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey),
            try makeTOTPEntry(title: "GitHub Work", sessionKey: sessionKey),
        ]

        coordinator.prepareOneTimeCodeCredentialList(for: [githubServiceIdentifier()])
        seedUnlockedVaultState(coordinator, entries: totpEntries, sessionKey: sessionKey)
        coordinator.activeDatabaseReference = databaseA

        coordinator.presentOTCMatchesOrFinish()
        let switcher = try XCTUnwrap(presenter.searchView?.databaseSwitcher, "The OTC picker offers the switcher")
        let target = try XCTUnwrap(switcher.databases.first { $0.id == databaseB.id })

        switcher.onSwitch(target, "gh")
        let prompt = try XCTUnwrap(presenter.unlockPrompt)
        presenter.searchView = nil

        prompt.onCancel()

        XCTAssertNil(presenter.cancelledError, "Cancelling a switch unlock must not cancel the request")
        let picker = try XCTUnwrap(presenter.searchView, "The OTC picker re-presents after the cancelled switch")
        XCTAssertEqual(
            picker.entries.map(\.title).sorted(),
            ["GitHub", "GitHub Work"],
            "The re-presented picker holds the TOTP entries again, not the password list"
        )
        XCTAssertEqual(picker.initialSearchText, "gh", "The typed text survives the cancelled switch")
        XCTAssertTrue(coordinator.hasPendingOTCListRequest, "The OTC list flag is retained until a completion path cleans up")
        XCTAssertEqual(coordinator.activeDatabaseReference?.id, databaseA.id)
    }

    /// The by-identity one-time-code route falls back to the list when its
    /// identity is stale. With one TOTP entry left for the site, that entry
    /// used to be turned into a code — answering a tapped suggestion with a
    /// credential the user did not choose (#132).
    func test_otcStaleFallback_singleRemainingMatch_presentsPickerInsteadOfFilling() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time-code requests require iOS 18 / macOS 15")
        }

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let remaining = try makeTOTPEntry(title: "GitHub", sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [remaining], sessionKey: sessionKey)
        coordinator.hasPendingOTCRequest = true
        coordinator.targetRecordIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded

        coordinator.completeOTCRequestFromPending()

        XCTAssertNil(
            presenter.completedOneTimeCode,
            "A stale suggestion must not be answered with whichever entry happens to be left"
        )
        let searchView = try XCTUnwrap(presenter.searchView, "The lone remaining match is offered instead")
        XCTAssertEqual(searchView.entries.map(\.title), ["GitHub"])
        searchView.onCancel()
    }

    // The parameters-driven passkey list flow is tested through
    // `presentPasskeyList(matches:expiredMatches:onSelect:)`:
    // `ASPasskeyCredentialRequestParameters` declares `init` as `NS_UNAVAILABLE`
    // (iOS 26.5 SDK), so the parameters themselves stay in an untested thin
    // wrapper. The shared `afterUnlock` dispatch that re-serves the request is
    // pinned by `test_switchDuringOTCList_reRunsOTCPickerAfterUnlock` and
    // `test_switchCancel_restoresPreviousDatabaseAndRepresentsSearch`.

    /// Device repro for the empty-fields dead end: a passkey-capable site
    /// sends the parameters-driven list request, the vault has no passkey for
    /// it, and the request was cancelled with `.credentialIdentityNotFound`
    /// right after a successful unlock — no picker, no fill. It must fall
    /// back to the password flow instead.
    func test_passkeyList_noMatches_fallsBackToPasswordFlow() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)

        coordinator.presentPasskeyList(matches: [], expiredMatches: []) { _ in
            XCTFail("Nothing to select: there are no passkey matches")
        }

        XCTAssertEqual(presenter.cancelledErrorCodes, [], "No-passkey-match must not cancel the request")
        let searchView = try XCTUnwrap(presenter.searchView, "The password picker must present instead")
        XCTAssertEqual(searchView.entries.count, 2)

        searchView.onSelect(entries[0])
        let credential = try XCTUnwrap(presenter.completedCredential)
        XCTAssertEqual(credential.user, "octocat")
        assertCleanedUp(coordinator)
    }

    func test_passkeyList_noMatchesAndNoMatchingPasswords_presentsSearchablePicker() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "Unrelated",
            username: "user",
            password: try EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://example.com/login"
        )

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        coordinator.presentPasskeyList(matches: [], expiredMatches: []) { _ in }

        XCTAssertEqual(presenter.cancelledErrorCodes, [])
        let searchView = try XCTUnwrap(presenter.searchView, "Even with nothing matching, the picker presents")
        XCTAssertTrue(searchView.entries.isEmpty)
        XCTAssertEqual(searchView.searchEntries.map(\.title), ["Unrelated"])
        XCTAssertEqual(searchView.initialSearchText, "")
    }

    /// A site with exactly one saved passkey had its assertion completed the
    /// moment the list request arrived, so the key icon answered a request to
    /// choose without ever showing a choice (#132).
    func test_passkeyList_singleMatch_presentsPickerInsteadOfAsserting() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey)
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        var selected: KPEntry?
        coordinator.presentPasskeyList(matches: [entry], expiredMatches: []) { selected = $0 }

        XCTAssertNil(selected, "A list request must not assert a passkey the user never picked")
        let searchView = try XCTUnwrap(presenter.searchView, "The lone passkey is offered instead")
        XCTAssertEqual(searchView.entries.map(\.id), [entry.id])

        searchView.onSelect(entry)

        XCTAssertEqual(selected?.id, entry.id, "Picking it still asserts that passkey")
    }

    func test_passkeyList_singleMatch_cancellingThePickerAssertsNothing() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey)
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        var selected: KPEntry?
        coordinator.presentPasskeyList(matches: [entry], expiredMatches: []) { selected = $0 }

        let searchView = try XCTUnwrap(presenter.searchView)
        searchView.onCancel()

        XCTAssertNil(selected)
        XCTAssertNil(presenter.completedAssertion, "Cancelling must assert nothing")
        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    /// What presenting a one-passkey list buys the user: the picker carries the
    /// database switcher, so a passkey for the same site in another database is
    /// reachable. Completing outright ended the request before it could be.
    func test_passkeyList_singleMatch_pickerOffersTheOtherEnabledDatabase() throws {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "passkey-a.kdbx")
        let databaseB = try makeRegisteredDatabase(named: "passkey-b.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey)
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)
        coordinator.activeDatabaseReference = databaseA

        coordinator.presentPasskeyList(matches: [entry], expiredMatches: []) { _ in }

        let switcher = try XCTUnwrap(presenter.searchView?.databaseSwitcher, "The list picker carries the switcher")
        XCTAssertEqual(Set(switcher.databases.map(\.id)), [databaseA.id, databaseB.id])
    }

    func test_passkeyList_expiredMatchesOnly_presentsExpiredPickerNotPasswordFallback() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let expired = try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey, expired: true)
        seedUnlockedVaultState(coordinator, entries: [expired], sessionKey: sessionKey)

        var selected: KPEntry?
        coordinator.presentPasskeyList(matches: [], expiredMatches: [expired]) { selected = $0 }

        let searchView = try XCTUnwrap(presenter.searchView, "Expired matches present the confirmation picker")
        XCTAssertEqual(searchView.entries.map(\.id), [expired.id])

        searchView.onSelect(expired)
        XCTAssertEqual(selected?.id, expired.id)
    }

    // MARK: - Database switcher: cancel semantics

    func test_switchCancel_restoresPreviousDatabaseAndRepresentsSearch() throws {
        let scenario = try makePresentedTwoDatabaseSearch()
        let switcher = try XCTUnwrap(scenario.presenter.searchView?.databaseSwitcher)
        let target = try XCTUnwrap(switcher.databases.first { $0.id == scenario.databaseB.id })

        switcher.onSwitch(target, "typed")
        let prompt = try XCTUnwrap(scenario.presenter.unlockPrompt)
        scenario.presenter.searchView = nil

        prompt.onCancel()

        XCTAssertNil(scenario.presenter.cancelledError, "Cancelling a switch unlock must not cancel the request")
        XCTAssertEqual(scenario.coordinator.activeDatabaseReference?.id, scenario.databaseA.id)
        XCTAssertNil(scenario.coordinator.pendingSwitchPreviousDatabaseReference)
        XCTAssertNil(scenario.coordinator.pendingSwitchSearchText, "The stash is consumed by the re-presentation")

        let searchView = try XCTUnwrap(scenario.presenter.searchView, "The previous database's search re-presents from retained state")
        XCTAssertEqual(searchView.entries.count, 2)
        XCTAssertEqual(searchView.initialSearchText, "typed")

        // The previous vault was never torn down: selecting still completes.
        searchView.onSelect(scenario.entries[0])
        let credential = try XCTUnwrap(scenario.presenter.completedCredential)
        XCTAssertEqual(credential.user, "octocat")
        XCTAssertEqual(credential.password, "hunter2")
        assertCleanedUp(scenario.coordinator)
    }

    func test_switchUnlockErrorCancel_restoresPreviousDatabase() async throws {
        let scenario = try makePresentedTwoDatabaseSearch()
        let switcher = try XCTUnwrap(scenario.presenter.searchView?.databaseSwitcher)
        let target = try XCTUnwrap(switcher.databases.first { $0.id == scenario.databaseB.id })

        switcher.onSwitch(target, "typed")
        let prompt = try XCTUnwrap(scenario.presenter.unlockPrompt)

        // The target has no cached KDBX bytes (its bookmarked file holds
        // placeholder bytes), so any password fails. This is also the
        // biometric-cancel-mid-switch shape: a cancelled biometric prompt
        // throws into the same showErrorAndRetry → error alert → Cancel path.
        let errorPresented = expectation(description: "unlock error presented")
        scenario.presenter.onUnlockErrorPresented = { errorPresented.fulfill() }
        prompt.onSubmitPassword("wrong-password")
        await fulfillment(of: [errorPresented], timeout: 10)

        scenario.presenter.searchView = nil
        let unlockError = try XCTUnwrap(scenario.presenter.unlockError)

        unlockError.onCancel()

        XCTAssertNil(scenario.presenter.cancelledError, "Cancelling a switch's failed unlock must not cancel the request")
        XCTAssertEqual(scenario.coordinator.activeDatabaseReference?.id, scenario.databaseA.id)
        XCTAssertNil(scenario.coordinator.pendingSwitchPreviousDatabaseReference)
        XCTAssertNotNil(scenario.coordinator.sessionKey, "The previous vault survives the failed switch")

        let searchView = try XCTUnwrap(scenario.presenter.searchView)
        XCTAssertEqual(searchView.entries.count, 2)
        XCTAssertEqual(searchView.initialSearchText, "typed")
    }

    func test_switchUnlockErrorRetry_staysPinnedToTarget() async throws {
        let scenario = try makePresentedTwoDatabaseSearch()
        let switcher = try XCTUnwrap(scenario.presenter.searchView?.databaseSwitcher)
        let target = try XCTUnwrap(switcher.databases.first { $0.id == scenario.databaseB.id })

        switcher.onSwitch(target, "typed")
        let prompt = try XCTUnwrap(scenario.presenter.unlockPrompt)

        let errorPresented = expectation(description: "unlock error presented")
        scenario.presenter.onUnlockErrorPresented = { errorPresented.fulfill() }
        prompt.onSubmitPassword("wrong-password")
        await fulfillment(of: [errorPresented], timeout: 10)

        scenario.presenter.unlockPrompt = nil
        let unlockError = try XCTUnwrap(scenario.presenter.unlockError)

        unlockError.onRetry()

        XCTAssertNotNil(scenario.presenter.unlockPrompt, "Retry re-presents the unlock prompt")
        XCTAssertEqual(
            scenario.coordinator.activeDatabaseReference?.id,
            scenario.databaseB.id,
            "The retry loop keeps targeting the switched-to database; only Cancel restores"
        )
        XCTAssertEqual(scenario.coordinator.pendingSwitchPreviousDatabaseReference?.id, scenario.databaseA.id)
        XCTAssertEqual(scenario.coordinator.pendingSwitchSearchText, "typed", "The stash is untouched until a search presents")
    }

    func test_unlockErrorRetryBeforeFailedPasswordAttemptReturns_presentsPromptAgain() async throws {
        try await assertSynchronousUnlockErrorRetryPresentsPrompt { $0.onSubmitPassword("wrong-password") }
    }

    func test_unlockErrorRetryBeforeFailedBiometricAttemptReturns_presentsPromptAgain() async throws {
        try await assertSynchronousUnlockErrorRetryPresentsPrompt { $0.onChooseBiometrics() }
    }

    /// The Mac unlock error is a blocking `NSAlert.runModal()`, so Try Again
    /// runs inside the failed attempt's task, before it returns.
    private func assertSynchronousUnlockErrorRetryPresentsPrompt(
        _ startAttempt: (CredentialProviderPresentingSpy.UnlockPrompt) -> Void
    ) async throws {
        let (coordinator, presenter) = makeCoordinator()
        _ = try seedResolvableDefaultDatabase()
        coordinator.unlockWorkOverride = { throw CocoaError(.fileReadCorruptFile) }

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        coordinator.presentUnlockPromptIfNeeded()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)

        let retried = expectation(description: "Try Again chosen while the error is up")
        presenter.onUnlockErrorPresented = {
            presenter.onUnlockErrorPresented = nil
            presenter.unlockPrompt = nil
            presenter.unlockError?.onRetry()
            retried.fulfill()
        }
        startAttempt(prompt)
        await fulfillment(of: [retried], timeout: 1)

        XCTAssertNotNil(presenter.unlockPrompt, "Try Again must re-present the unlock prompt")
        XCTAssertNil(presenter.cancelledError)
    }

    // MARK: - Extension memory budget (issue #57)

    /// A database whose Argon2 memory exceeds the extension's budget must fail
    /// with an explanation. Without the pre-flight the allocation kills the
    /// process instead, which is what the reporter saw: AutoFill doing nothing
    /// at all while the same vault opened fine in the app.
    func test_unlockOverBudgetDatabase_surfacesTheLimitInsteadOfDerivingTheKey() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)

        // The fixture's header declares 64 MiB of Argon2 memory, which Argon2
        // takes as one allocation, so a budget below that cannot cover it.
        let budget: UInt64 = 32 * 1024 * 1024
        coordinator.memoryBudgetOverride = budget

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)

        let errorPresented = expectation(description: "unlock error presented")
        presenter.onUnlockErrorPresented = { errorPresented.fulfill() }
        prompt.onSubmitPassword("testpassword123")
        await fulfillment(of: [errorPresented], timeout: 10)

        let expectedFailure = AutoFillMemoryLimit.BudgetExceeded(
            requiredBytes: 64 * 1024 * 1024,
            availableBytes: budget
        )
        XCTAssertEqual(presenter.unlockError?.message, expectedFailure.errorDescription)
        XCTAssertNil(presenter.searchView, "The vault must not open")
        XCTAssertNil(coordinator.sessionKey, "The pre-flight runs before any vault state exists")
    }

    /// The correct password against the same fixture still opens once the
    /// budget covers it — the guard must not become a blanket refusal.
    func test_unlockWithinBudget_proceedsNormally() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)

        coordinator.memoryBudgetOverride = 512 * 1024 * 1024

        coordinator.prepareCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)]
        )
        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)

        let searchPresented = expectation(description: "search view presented")
        presenter.onSearchViewPresented = { searchPresented.fulfill() }
        presenter.onUnlockErrorPresented = {
            XCTFail("Unlock must succeed: \(presenter.unlockError?.message ?? "unknown error")")
        }

        prompt.onSubmitPassword("testpassword123")
        await fulfillment(of: [searchPresented], timeout: 60)

        XCTAssertFalse(try XCTUnwrap(presenter.searchView).searchEntries.isEmpty)
    }

    // MARK: - Express unlock

    /// Quick unlock of an unchanged database uses the express key read beside
    /// the quick-unlock key, so the extension runs no KDF, and writes both
    /// back as the app does.
    func test_biometricUnlock_opensWithTheExpressKeyWithoutTheKDF() async throws {
        let bundle = Bundle(for: Self.self)
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let data = try KDBXTestFixture.test.data(in: bundle)
        try seedDatabaseBytes(data, for: database)
        let compositeKey = KDBXCrypto.compositeKey(password: "testpassword123")
        let expressKey = try XCTUnwrap(ExpressUnlock.parse(
            data: data, compositeKey: compositeKey, cachedKey: nil,
            sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .autoFillExtension
        ).keyToStore)
        let derivations = DerivationCounter()
        let persisted = PersistedQuickUnlockKeys()
        configureQuickUnlock(
            coordinator,
            keys: QuickUnlockKeys(storedKey: compositeKey, expressKey: expressKey),
            derivations: derivations,
            persisted: persisted
        )

        try await unlockWithBiometricsAndPresentSearch(coordinator, presenter)

        XCTAssertEqual(derivations.count, 0, "The express key must replace the KDF")
        XCTAssertEqual(persisted.lastMasterKeyEntered, false, "Quick unlock must not extend the password interval")
        XCTAssertEqual(persisted.last?.storedKey, compositeKey)
        XCTAssertEqual(persisted.last?.expressKey, expressKey)
    }

    /// Once the interval has started, a quick unlock the express key opened
    /// would store back exactly what it read, so it writes nothing.
    func test_biometricUnlock_expressKeyWithTheIntervalStarted_skipsTheKeychainRewrite() async throws {
        let bundle = Bundle(for: Self.self)
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let data = try KDBXTestFixture.test.data(in: bundle)
        try seedDatabaseBytes(data, for: database)
        let compositeKey = KDBXCrypto.compositeKey(password: "testpassword123")
        let expressKey = try XCTUnwrap(ExpressUnlock.parse(
            data: data, compositeKey: compositeKey, cachedKey: nil,
            sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .autoFillExtension
        ).keyToStore)
        QuickUnlockKeychain.recordMasterKeyEntry(for: database.id)
        defer { QuickUnlockKeychain.removeMasterKeyEntry(for: database.id) }
        let derivations = DerivationCounter()
        let persisted = PersistedQuickUnlockKeys()
        configureQuickUnlock(
            coordinator,
            keys: QuickUnlockKeys(storedKey: compositeKey, expressKey: expressKey),
            derivations: derivations,
            persisted: persisted
        )

        try await unlockWithBiometricsAndPresentSearch(coordinator, presenter)

        XCTAssertEqual(derivations.count, 0)
        XCTAssertNil(persisted.last, "An unchanged quick unlock must not rewrite the Keychain items")
        XCTAssertTrue(QuickUnlockKeychain.isRewriteRedundant(afterExpressUnlockOf: database))
        SettingsService.quickUnlockPasswordInterval = .always
        XCTAssertFalse(QuickUnlockKeychain.isRewriteRedundant(afterExpressUnlockOf: database),
                       "Always must still expire the items")
    }

    /// The database is read while the biometric prompt is up, and the
    /// unlock opens the bytes read then.
    func test_biometricUnlock_readsTheDatabaseWhileThePromptIsUp() async throws {
        let bundle = Bundle(for: Self.self)
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: bundle), for: database)
        let derivations = DerivationCounter()
        configureQuickUnlock(
            coordinator,
            keys: QuickUnlockKeys(storedKey: KDBXCrypto.compositeKey(password: "testpassword123")),
            derivations: derivations,
            persisted: PersistedQuickUnlockKeys()
        )
        coordinator.biometricQuickUnlockKeys = { [weak coordinator] _, _ in
            let prefetch = try XCTUnwrap(coordinator?.unlockPrefetchForTesting)
            await prefetch.completion.value
            XCTAssertFalse(prefetch.isCancelled())
            try self.seedDatabaseBytes(Data("not a database".utf8), for: database)
            return QuickUnlockKeys(storedKey: KDBXCrypto.compositeKey(password: "testpassword123"))
        }

        try await unlockWithBiometricsAndPresentSearch(coordinator, presenter)

        XCTAssertEqual(derivations.count, 1)
        XCTAssertFalse(try XCTUnwrap(presenter.searchView).searchEntries.isEmpty)
    }

    /// A failed prompt cancels the read it started and writes nothing.
    func test_silentFill_failedPrompt_cancelsTheDatabaseRead() async throws {
        SettingsService.quickAutoFillEnabled = true
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)
        let registryBefore = DatabaseListStore.databases
        let (coordinator, presenter) = makeCoordinator()
        coordinator.hasQuickUnlockKey = { _ in true }
        coordinator.expireQuickUnlockIfDue = { _ in false }
        coordinator.biometricQuickUnlockKeys = { _, _ in throw CancellationError() }
        let cancelled = expectation(description: "request cancelled")
        presenter.onCancelRequest = { _ in cancelled.fulfill() }

        coordinator.provideCredentialWithoutUserInteraction(
            for: makePasswordIdentity(
                recordIdentifier: CredentialRecordIdentifier(databaseID: database.id, entryID: UUID()).encoded
            )
        )
        await fulfillment(of: [cancelled], timeout: 10)

        let prefetch = try XCTUnwrap(coordinator.unlockPrefetchForTesting)
        XCTAssertTrue(prefetch.isCancelled())
        await prefetch.completion.value
        XCTAssertEqual(presenter.cancelledError?.code, .userInteractionRequired)
        XCTAssertEqual(DatabaseListStore.databases, registryBefore)
        assertCleanedUp(coordinator)
    }

    /// A key for an older version, or one whose bytes do not open the file,
    /// costs only the KDF: the unlock succeeds without a prompt or error and
    /// stores the current version's key.
    func test_biometricUnlock_withAnExpressKeyThatDoesNotOpenTheFileFallsBackToTheKDF() async throws {
        let bundle = Bundle(for: Self.self)
        let data = try KDBXTestFixture.test.data(in: bundle)
        let compositeKey = KDBXCrypto.compositeKey(password: "testpassword123")
        let header = try ExpressUnlock.parse(
            data: data, compositeKey: compositeKey, cachedKey: nil,
            sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .autoFillExtension
        ).header
        let damaged = ExpressUnlockKey(
            binding: try XCTUnwrap(ExpressUnlockKey.binding(kdfParameters: header.kdfParameters, compositeKey: compositeKey)),
            transformedKey: SymmetricKey(size: .bits256)
        )
        let olderVersion = ExpressUnlockKey(binding: Data(repeating: 1, count: 32), transformedKey: SymmetricKey(size: .bits256))

        for cachedKey in [damaged, olderVersion] {
            DatabaseListStore.clearAll()
            let (coordinator, presenter) = makeCoordinator()
            let database = try seedResolvableDefaultDatabase()
            try seedDatabaseBytes(data, for: database)
            let derivations = DerivationCounter()
            let persisted = PersistedQuickUnlockKeys()
            configureQuickUnlock(
                coordinator,
                keys: QuickUnlockKeys(storedKey: compositeKey, expressKey: cachedKey),
                derivations: derivations,
                persisted: persisted
            )

            try await unlockWithBiometricsAndPresentSearch(coordinator, presenter)

            XCTAssertEqual(derivations.count, 1)
            let stored = try XCTUnwrap(persisted.last?.expressKey)
            XCTAssertNotEqual(stored, cachedKey)
            XCTAssertTrue(stored.matches(kdfParameters: header.kdfParameters, compositeKey: compositeKey))
        }
    }

    /// "Use Password" in the biometric prompt asks for the password; a real
    /// failure still says what went wrong.
    func test_biometricUnlock_choosingThePassword_asksForItWithoutAnError() async throws {
        for code in [LAError.userFallback, .authenticationFailed] {
            DatabaseListStore.clearAll()
            let (coordinator, presenter) = makeCoordinator()
            let database = try seedResolvableDefaultDatabase()
            try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)
            coordinator.hasQuickUnlockKey = { _ in true }
            coordinator.expireQuickUnlockIfDue = { _ in false }
            coordinator.biometricQuickUnlockKeys = { _, _ in throw LAError(code) }
            coordinator.prepareCredentialList(
                for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)]
            )
            coordinator.presentationDidBecomeActive()
            let firstPrompt = try XCTUnwrap(presenter.unlockPrompt)
            presenter.unlockPrompt = nil

            firstPrompt.onChooseBiometrics()
            for _ in 0..<500 where presenter.unlockPrompt == nil && presenter.unlockError == nil {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertEqual(presenter.unlockPrompt != nil, code == .userFallback)
            XCTAssertEqual(presenter.unlockError != nil, code == .authenticationFailed)
        }
    }

    func test_passwordUnlock_storesTheOpenedVersionsExpressKey() async throws {
        let bundle = Bundle(for: Self.self)
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let data = try KDBXTestFixture.test.data(in: bundle)
        try seedDatabaseBytes(data, for: database)
        let persisted = PersistedQuickUnlockKeys()
        coordinator.persistLocalQuickUnlockKeys = { keys, _, masterKeyEntered in
            persisted.record(keys, masterKeyEntered: masterKeyEntered)
            return true
        }

        _ = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)

        let compositeKey = KDBXCrypto.compositeKey(password: "testpassword123")
        XCTAssertEqual(persisted.lastMasterKeyEntered, true, "A typed password restarts the password interval")
        XCTAssertEqual(persisted.last?.storedKey, compositeKey)
        let expressKey = try XCTUnwrap(persisted.last?.expressKey)
        XCTAssertTrue(try ExpressUnlock.parse(
            data: data, compositeKey: compositeKey, cachedKey: expressKey,
            sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .autoFillExtension
        ).usedCachedKey)
    }

    func test_passwordUnlock_keyFileDatabase_combinesThePasswordWithTheRememberedKeyFile() async throws {
        let bundle = Bundle(for: Self.self)
        let fixture = KDBXTestFixture.demoKeyfile
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedKeyFileDefaultDatabase(fixture, bundle: bundle)
        XCTAssertNotNil(DatabaseListStore.resolveKeyFileURL(for: database))
        #if os(macOS)
        // The bookmark in the list is bound to the app; the extension has its own.
        AutoFillKeyFileAccess.refresh { source in
            try? SecurityScopedBookmarkManager.resolveURL(from: source)?.url.bookmarkData()
        }
        #endif
        let persisted = PersistedQuickUnlockKeys()
        coordinator.persistLocalQuickUnlockKeys = { keys, _, masterKeyEntered in
            persisted.record(keys, masterKeyEntered: masterKeyEntered)
            return true
        }

        _ = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter, password: fixture.password)

        XCTAssertEqual(persisted.last?.storedKey, try fixture.compositeKey(in: bundle))
    }

    /// A key file the extension cannot reach must not turn into a
    /// password-only unlock that reports a wrong password.
    func test_passwordUnlock_keyFileDatabase_unreachableKeyFile_reportsTheKeyFile() async throws {
        let bundle = Bundle(for: Self.self)
        let fixture = KDBXTestFixture.demoKeyfile
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedKeyFileDefaultDatabase(fixture, bundle: bundle)
        let keyFileURL = try XCTUnwrap(DatabaseListStore.resolveKeyFileURL(for: database))
        try FileManager.default.removeItem(at: keyFileURL.deletingLastPathComponent())
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        presenter.isPresentationActive = true

        coordinator.prepareCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)]
        )
        coordinator.presentationDidBecomeActive()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)
        let errorPresented = expectation(description: "unlock error presented")
        presenter.onUnlockErrorPresented = { errorPresented.fulfill() }
        prompt.onSubmitPassword(fixture.password)
        await fulfillment(of: [errorPresented], timeout: 60)

        let message = try XCTUnwrap(presenter.unlockError?.message)
        #if os(macOS)
        XCTAssertEqual(message, String(localized: "AutoFill couldn't read the key file saved for this database. Quit KeeForge, open it again and try again. If that doesn't help, check in KeeForge that the key file is still available."))
        #else
        XCTAssertEqual(message, String(localized: "AutoFill couldn't read the key file saved for this database. Open the database in the KeeForge app and check that its key file is still available."))
        #endif
        XCTAssertNil(coordinator.sessionKey)
    }

    /// A silent fill reads the quick-unlock item only while the master
    /// password is not due; once it is, the system must bring up the UI.
    func test_silentFill_overdueMasterPassword_requiresInteractionWithoutReadingTheKey() async throws {
        SettingsService.quickAutoFillEnabled = true
        let database = try seedResolvableDefaultDatabase()

        for overdue in [false, true] {
            let (coordinator, presenter) = makeCoordinator()
            var keyReads = 0
            coordinator.hasQuickUnlockKey = { _ in true }
            coordinator.expireQuickUnlockIfDue = { _ in overdue }
            coordinator.biometricQuickUnlockKeys = { _, _ in
                keyReads += 1
                throw CancellationError()
            }
            let cancelled = expectation(description: "request cancelled, overdue \(overdue)")
            presenter.onCancelRequest = { _ in cancelled.fulfill() }

            coordinator.provideCredentialWithoutUserInteraction(
                for: makePasswordIdentity(
                    recordIdentifier: CredentialRecordIdentifier(databaseID: database.id, entryID: UUID()).encoded
                )
            )
            await fulfillment(of: [cancelled], timeout: 10)

            XCTAssertEqual(presenter.cancelledError?.code, .userInteractionRequired)
            XCTAssertEqual(keyReads, overdue ? 0 : 1, "overdue \(overdue)")
            assertCleanedUp(coordinator)
        }
    }

    /// The interval can run out while the prompt is up. Tapping the biometric
    /// option then asks for the password instead of reading the item, and
    /// the password opens the vault.
    func test_biometricTap_afterTheIntervalRanOut_fallsBackToThePasswordWithoutReading() async throws {
        SettingsService.autoUnlockWithFaceID = false
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        var overdue = false
        var keyReads = 0
        coordinator.hasQuickUnlockKey = { _ in true }
        coordinator.expireQuickUnlockIfDue = { _ in overdue }
        coordinator.biometricQuickUnlockKeys = { _, _ in
            keyReads += 1
            return QuickUnlockKeys(storedKey: KDBXCrypto.compositeKey(password: "testpassword123"))
        }

        coordinator.prepareCredentialList(
            for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)]
        )
        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()
        let offered = try XCTUnwrap(presenter.unlockPrompt)
        XCTAssertNotNil(offered.biometricOptionTitle)

        overdue = true
        presenter.unlockPrompt = nil
        offered.onChooseBiometrics()

        let fallback = try XCTUnwrap(presenter.unlockPrompt, "The password prompt comes back")
        XCTAssertNil(fallback.biometricOptionTitle)
        XCTAssertEqual(keyReads, 0)

        let searchPresented = expectation(description: "search view presented")
        presenter.onSearchViewPresented = { searchPresented.fulfill() }
        fallback.onSubmitPassword("testpassword123")
        await fulfillment(of: [searchPresented], timeout: 60)
        XCTAssertEqual(keyReads, 0)
    }

    /// With Always, quick unlock is never offered and a password unlock
    /// leaves no quick-unlock item and no interval start behind.
    func test_alwaysPasswordInterval_passwordUnlockPersistsNothing() async throws {
        SettingsService.quickUnlockPasswordInterval = .always
        SettingsService.autoUnlockWithFaceID = false
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)
        coordinator.hasQuickUnlockKey = { _ in true }
        let stored = OSAllocatedUnfairLock(initialState: [Bool]())
        coordinator.persistLocalQuickUnlockKeys = { keys, reference, masterKeyEntered in
            let result = QuickUnlockKeychain.persistKeychainItems(keys, for: reference, masterKeyEntered: masterKeyEntered) == .stored
            stored.withLock { $0.append(result) }
            return result
        }

        _ = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)

        XCTAssertNil(presenter.unlockPrompt?.biometricOptionTitle, "Always never offers quick unlock")
        XCTAssertEqual(stored.withLock { $0 }, [false])
        XCTAssertFalse(KeychainService.hasStoredKey(for: database.id))
        let intervalStarts = AppGroupContainer.defaults.dictionary(forKey: "KeeForge.quickUnlockMasterKeyEntries")
        XCTAssertNil(intervalStarts?[database.id.uuidString])
    }

    /// An express-unlock key opens a file without running its KDF, so a
    /// header over the extension's Argon2 memory ceiling opens but could
    /// never be saved here. Write flows are withheld or refused up front.
    func test_expressUnlock_kdfOverTheExtensionCeiling_withholdsWriteFlows() async throws {
        for (memory, writable) in [(UInt64(64) << 20, true), (UInt64(600) << 20, false)] {
            DatabaseListStore.clearAll()
            let (coordinator, presenter) = makeCoordinator()
            let database = try seedResolvableDefaultDatabase()
            let compositeKey = KDBXCrypto.compositeKey(password: "testpassword123")
            let written = try writeFixture(argon2MemoryBytes: memory, compositeKey: compositeKey)
            try seedDatabaseBytes(written.data, for: database)
            let derivations = DerivationCounter()
            configureQuickUnlock(
                coordinator,
                keys: QuickUnlockKeys(storedKey: compositeKey, expressKey: try XCTUnwrap(written.expressKey)),
                derivations: derivations,
                persisted: PersistedQuickUnlockKeys()
            )
            coordinator.memoryBudgetOverride = 8 << 30

            try await unlockWithBiometricsAndPresentSearch(
                coordinator,
                presenter,
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "https://login.example.test", type: .URL)
            )

            let name = "Argon2 memory \(memory >> 20) MiB"
            XCTAssertEqual(derivations.count, 0, "The express key opened it: \(name)")
            let searchView = try XCTUnwrap(presenter.searchView, name)
            XCTAssertEqual(searchView.urlAddition != nil, writable, name)
            #if os(iOS)
            XCTAssertEqual(searchView.onCreateEntry != nil, writable, name)
            #endif
            XCTAssertEqual(coordinator.kdfWriteRefusalMessage == nil, writable, name)

            guard !writable else { continue }
            coordinator.pendingPasskeyRegistrationRequest = makePasskeyRequest(recordIdentifier: nil)
            XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
            let notice = try XCTUnwrap(presenter.readOnlyNotice, name)
            XCTAssertEqual(notice.message, coordinator.kdfWriteRefusalMessage)
            let expectedError = KDBXContainer.ParseError.kdfResourceLimitExceeded(
                iterations: 2,
                memoryBytes: memory,
                parallelism: 1
            )
            XCTAssertEqual(notice.message, expectedError.localizedDescription)
            XCTAssertNil(presenter.passkeyCreator, "Registration is refused before the creator")
            coordinator.cancelRequest(code: .userCanceled)
        }
    }

    /// The stored key of a hardware-key database is only a pre-key. Even with
    /// an express key that would open the file, biometrics alone must not
    /// unlock it: nothing is read, and the YubiKey explanation is shown.
    func test_hardwareKeyDatabase_biometricUnlockReadsNoKeysAndStaysLocked() async throws {
        let (coordinator, presenter) = makeCoordinator()
        var reference = try seedResolvableDefaultDatabase()
        reference.hardwareKey = HardwareKeyConfiguration(transport: .nfc, slot: .two)
        DatabaseListStore.testUpsert(reference)
        var keyReads = 0
        coordinator.biometricQuickUnlockKeys = { _, _ in
            keyReads += 1
            return QuickUnlockKeys(storedKey: SymmetricKey(size: .bits256))
        }
        let persisted = PersistedQuickUnlockKeys()
        coordinator.persistLocalQuickUnlockKeys = { keys, _, masterKeyEntered in
            persisted.record(keys, masterKeyEntered: masterKeyEntered)
            return true
        }
        presenter.isPresentationActive = true

        coordinator.prepareCredentialList(for: [githubServiceIdentifier()])
        coordinator.presentUnlockPromptIfNeeded()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)
        let errorPresented = expectation(description: "unlock error presented")
        presenter.onUnlockErrorPresented = { errorPresented.fulfill() }
        prompt.onChooseBiometrics()
        await fulfillment(of: [errorPresented], timeout: 10)

        XCTAssertTrue(try XCTUnwrap(presenter.unlockError?.message).contains("YubiKey"))
        XCTAssertEqual(keyReads, 0)
        XCTAssertNil(persisted.last)
        XCTAssertNil(presenter.searchView)
    }

    func testLocalLegacyUnlockUsesRealKeychainOnlyWriterWithoutReenteringOwner() async throws {
        var database = try seedResolvableDefaultDatabase()
        database.legacyKeychainFilename = "legacy-unlock-\(UUID().uuidString).kdbx"
        DatabaseListStore.testUpsert(database)
        let original = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        try seedDatabaseBytes(original, for: database)
        let key = KDBXCrypto.compositeKey(password: "testpassword123")
        do { try KeychainService.storeCompositeKey(key, for: database.id) }
        catch { throw XCTSkip("Real Keychain writes unavailable: \(error)") }
        defer { KeychainService.deleteCompositeKey(for: database.id) }
        guard KeychainService.shouldStoreQuickUnlockKey(for: database.id, legacyFilename: database.legacyKeychainFilename) else {
            throw XCTSkip("This host cannot refresh a real quick-unlock item")
        }
        let previous = SettingsService.quickUnlockPasswordInterval
        SettingsService.quickUnlockPasswordInterval = .never
        defer { SettingsService.quickUnlockPasswordInterval = previous }
        let (coordinator, presenter) = makeCoordinator()
        _ = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)
        XCTAssertTrue(KeychainService.hasStoredKey(for: database.id))
        XCTAssertTrue(KeychainService.hasExpressUnlockKey(for: database.id))
        XCTAssertNil(DatabaseListStore.databases.first { $0.id == database.id }?.legacyKeychainFilename)
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: database.id))
        coordinator.cleanup()
    }

    func testLocalReadProviderPauseAllowsCleanupAndCannotPublishOrFillLate() async throws {
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)
        let (coordinator, presenter) = makeCoordinator()
        let entered = expectation(description: "AutoFill enters read publication provider")
        let joined = expectation(description: "AutoFill publication worker joined")
        let promptReady = expectation(description: "AutoFill prompt ready")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let effects = OSAllocatedUnfairLock(initialState: 0)
        let live = DatabaseListStore.KeyCommitPublicationIO()
        var io = live
        io.coordinate = { target, registry, accessor in
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            guard release.wait(timeout: .now() + 15) == .success else { throw CancellationError() }
            try live.coordinate(target, registry, accessor)
        }
        io.didFinish = { joined.fulfill() }
        coordinator.localReadPublicationIO = io
        coordinator.persistLocalQuickUnlockKeys = { _, _, _ in effects.withLock { $0 += 1 }; return true }
        presenter.onUnlockPromptPresented = { promptReady.fulfill() }
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        presenter.isPresentationActive = true
        coordinator.prepareCredentialList(for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)])
        coordinator.presentationDidBecomeActive()
        await fulfillment(of: [promptReady], timeout: 15)
        try XCTUnwrap(presenter.unlockPrompt).onSubmitPassword("testpassword123")
        let task = try XCTUnwrap(coordinator.unlockTask)
        await fulfillment(of: [entered], timeout: 30)
        coordinator.cleanup()
        XCTAssertNil(coordinator.sessionKey)
        XCTAssertNil(coordinator.compositeKey)
        release.signal()
        await fulfillment(of: [joined], timeout: 7)
        await task.value
        XCTAssertEqual(effects.withLock { $0 }, 0)
        XCTAssertNil(presenter.searchView)
        XCTAssertNil(presenter.completedCredential)
        XCTAssertNil(coordinator.sessionKey)
    }

    func testFinishedReadPublicationFailureBeforeClaimKeepsFillAndExplicitActionsAvailable() async throws {
        let database = try seedResolvableDefaultDatabase()
        let bytes = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        try seedDatabaseBytes(bytes, for: database)
        _ = try makeRegisteredDatabase(named: "another-database.kdbx")
        let (coordinator, presenter) = makeCoordinator()
        let finished = expectation(description: "failed worker positively finishes")
        let promptReady = expectation(description: "interactive prompt")
        let effects = OSAllocatedUnfairLock(initialState: 0)
        var io = DatabaseListStore.KeyCommitPublicationIO()
        io.coordinate = { _, _, _ in throw CocoaError(.fileReadUnknown) }
        io.didFinish = { finished.fulfill() }
        coordinator.localReadPublicationIO = io
        coordinator.persistLocalQuickUnlockKeys = { _, _, _ in effects.withLock { $0 += 1 }; return true }
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        presenter.onUnlockPromptPresented = { promptReady.fulfill() }
        presenter.isPresentationActive = true
        coordinator.prepareCredentialList(for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)])
        coordinator.presentationDidBecomeActive()
        await fulfillment(of: [promptReady], timeout: 15)
        try XCTUnwrap(presenter.unlockPrompt).onSubmitPassword("testpassword123")
        let task = try XCTUnwrap(coordinator.unlockTask)
        await fulfillment(of: [finished], timeout: 30)
        await task.value
        let picker = try XCTUnwrap(presenter.searchView)
        XCTAssertNotNil(picker.databaseSwitcher, "A finished no-effect rejection must not retain the timeout latch")
        XCTAssertNotNil(picker.urlAddition, "A separate supported action remains available after confirmed no-effect failure")
        XCTAssertEqual(effects.withLock { $0 }, 0)
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: database)), bytes)
        let entry = try XCTUnwrap(picker.searchEntries.first { $0.hasPassword && !$0.isExpired() })
        picker.onSelect(entry)
        XCTAssertNotNil(presenter.completedCredential)
        XCTAssertNil(coordinator.sessionKey)
    }

    func testPublicationPermitDistinguishesPendingClaimAndObservedWorkerCompletion() {
        let pending = DatabaseListStore.KeyCommitPublicationPermit(actionID: UUID(), lockCycleID: 1)
        pending.close()
        XCTAssertEqual(pending.workerCompletion, .pending, "Closing permission does not prove a worker has exited")
        XCTAssertFalse(pending.claim())
        pending.finishWorker()
        XCTAssertEqual(pending.workerCompletion, .finishedWithoutClaim)
        let claimed = DatabaseListStore.KeyCommitPublicationPermit(actionID: UUID(), lockCycleID: 1)
        XCTAssertTrue(claimed.claim())
        claimed.close()
        XCTAssertEqual(claimed.workerCompletion, .claimedPending)
        claimed.finishWorker()
        XCTAssertEqual(claimed.workerCompletion, .finishedAfterClaim)
        XCTAssertFalse(claimed.claim())
    }

    func testClaimedLocalReadTimeoutStillOffersFillWithoutBlockingOnTheRegistry() async throws {
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)
        let (coordinator, presenter) = makeCoordinator()
        let entered = expectation(description: "AutoFill keychain effect claimed")
        let joined = expectation(description: "AutoFill claimed worker joined")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let effects = OSAllocatedUnfairLock(initialState: 0)
        let claimedAt = OSAllocatedUnfairLock(initialState: Optional<Date>.none)
        var io = DatabaseListStore.KeyCommitPublicationIO()
        io.didFinish = { joined.fulfill() }
        coordinator.localReadPublicationIO = io
        coordinator.localReadPublicationTimeout = .seconds(1)
        coordinator.persistLocalQuickUnlockKeys = { _, _, _ in
            claimedAt.withLock { $0 = .now }
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 15), .success)
            effects.withLock { $0 += 1 }
            return true
        }
        let opening = Task { _ = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter) }
        do {
            await fulfillment(of: [entered], timeout: 30)
            try await opening.value
            let picker = try XCTUnwrap(presenter.searchView)
            XCTAssertLessThan(Date.now.timeIntervalSince(try XCTUnwrap(claimedAt.withLock { $0 })), 5,
                "Presenting valid fill must not wait for the claimed Keychain worker")
            let entry = try XCTUnwrap(picker.searchEntries.first { $0.hasPassword && !$0.isExpired() })
            XCTAssertNil(picker.databaseSwitcher, "Unknown claimed publication must not wait on its held registry authority")
            picker.onSelect(entry)
            XCTAssertNotNil(presenter.completedCredential, "Valid authenticated credentials remain usable")
            XCTAssertNil(coordinator.sessionKey)
            release.signal()
            await fulfillment(of: [joined], timeout: 7)
            XCTAssertEqual(effects.withLock { $0 }, 1, "Claimed IO can finish after filling/cleanup without restoring secrets")
            XCTAssertNil(coordinator.sessionKey)
        } catch {
            release.signal()
            await fulfillment(of: [joined], timeout: 7)
            _ = await opening.result
            throw error
        }
    }

    func testLateOldLocalUnlockCannotOverwriteRekeyKeysAndStillFillsCredentials() async throws {
        let selector = #function
        for unconfirmed in [true, false] {
            let trace = TestDatabaseSupport.LocalPublicationTrace()
            var database = try seedResolvableDefaultDatabase()
            database.legacyKeychainFilename = "late-legacy-\(UUID().uuidString).kdbx"
            DatabaseListStore.testUpsert(database)
            let original = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
            try seedDatabaseBytes(original, for: database)
            let (coordinator, presenter) = makeCoordinator()
            defer { coordinator.cleanup() }
            let promptPresented = expectation(description: "unlock prompt presented")
            presenter.onUnlockPromptPresented = { promptPresented.fulfill() }
            coordinator.prepareCredentialList(for: [ASCredentialServiceIdentifier(identifier: "no-such-service.example", type: .domain)])
            presenter.isPresentationActive = true
            coordinator.presentationDidBecomeActive()
            await fulfillment(of: [promptPresented], timeout: 15)
            presenter.onUnlockPromptPresented = nil
            let prompt = try XCTUnwrap(presenter.unlockPrompt)
            let parsedOldRead = expectation(description: "old snapshot reaches KDF")
            let resume = DispatchSemaphore(value: 0)
            defer { resume.signal() }
            let lifecycle = OSAllocatedUnfairLock(initialState: (kdfEntered: false, kdfExited: false, taskFinished: false, publicationFinished: false))
            let completed = XCTestExpectation(description: "actual unlock Task completed")
            let drained = XCTestExpectation(description: "actual unlock Task completed after cleanup")
            let published = XCTestExpectation(description: "actual read publication worker completed")
            let publicationDrained = XCTestExpectation(description: "actual read publication worker completed after cleanup")
            var readIO = DatabaseListStore.KeyCommitPublicationIO()
            readIO.didFinish = {
                lifecycle.withLock { $0.publicationFinished = true }
                published.fulfill()
                publicationDrained.fulfill()
            }
            coordinator.localReadPublicationIO = readIO
            coordinator.memoryBudgetOverride = 512 * 1024 * 1024
            coordinator.keyDerivationOverride = { key, parameters, policy in
                lifecycle.withLock { $0.kdfEntered = true }
                defer { lifecycle.withLock { $0.kdfExited = true } }
                parsedOldRead.fulfill()
                guard resume.wait(timeout: .now() + 60) == .success else { throw CancellationError() }
                return try KDBXKeyDerivation.deriveKey(compositeKey: key, parameters: parameters, policy: policy)
            }
            let stored = OSAllocatedUnfairLock(initialState: (composite: Optional<SymmetricKey>.none, express: Optional<ExpressUnlockKey>.none))
            let latePublications = OSAllocatedUnfairLock(initialState: 0)
            coordinator.persistLocalQuickUnlockKeys = { keys, _, _ in
                latePublications.withLock { $0 += 1 }; stored.withLock { $0.composite = keys.storedKey; $0.express = keys.expressKey }
                return true
            }
            prompt.onSubmitPassword("testpassword123")
            let loading = try XCTUnwrap(coordinator.unlockTask)
            Task {
                await loading.value
                lifecycle.withLock { $0.taskFinished = true }
                completed.fulfill()
                drained.fulfill()
            }
            func cleanupAndJoin(at stage: String) async {
                let publicationMayHaveStarted = lifecycle.withLock { $0.kdfExited }
                // Revoking the generation before KDF return prevents publication from starting afterwards.
                coordinator.cleanup()
                loading.cancel()
                resume.signal()
                let pending = publicationMayHaveStarted ? [drained, publicationDrained] : [drained]
                let result = await XCTWaiter.fulfillment(of: pending, timeout: 7)
                let observed = lifecycle.withLock { $0 }
                guard result == .completed, observed.taskFinished,
                      !publicationMayHaveStarted || observed.publicationFinished else {
                    let failure = "\(selector) stage=\(stage) cleanupJoinTimeout=7 waiter=\(result) kdfEntered=\(observed.kdfEntered) kdfExited=\(observed.kdfExited) taskFinished=\(observed.taskFinished) publicationFinished=\(observed.publicationFinished)"
                    XCTFail(failure)
                    // An unquiesced worker must not race tearDown or another test's shared-store reset.
                    fatalError(failure)
                }
            }
            await fulfillment(of: [parsedOldRead], timeout: 60)
            guard lifecycle.withLock({ $0.kdfEntered }) else {
                await cleanupAndJoin(at: "KDF-entry")
                return
            }
            let live = LocalDatabaseSaver.Environment.live
            let app = DatabaseViewModel(databaseReference: database, localPublicationFailure: { trace.record($0, $1) }, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
                var environment = live
                environment.localPublicationFailure = { trace.record($0, $1) }
                environment.replaceFileAtomically = { bytes, target, baseline, authorization in
                    var io = LocalDatabaseSaver.ReplacementIO()
                    io.observedFailure = { trace.record("replacement-" + $0, $1) }
                    if unconfirmed { io.synchronize = { _ in throw POSIXError(.EIO) } }
                    return try LocalDatabaseSaver.replaceFileAtomically(bytes, at: target, expectedSHA512: baseline, authorization: authorization, io: io)
                }
                return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                    openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                    newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
            }, localReadKeyPersistOperation: { keys, _, _ in
                stored.withLock { $0.composite = keys.storedKey; $0.express = keys.expressKey }; return true
            }, expressUnlockKeySaveOperation: { key, _ in stored.withLock { $0.express = key } }, storedKeyPresenceCheck: { _ in true },
                storedKeyStoreOperation: { key, _ in stored.withLock { $0.composite = key } })
            defer { app.lock() }
            var stage = "app-unlock"
            do {
                await app.unlock(password: "testpassword123")
                stage = "app-rekey"
                do {
                    try await app.changeMasterKey(newPassword: "new late-unlock key", newKeyFileData: nil,
                        newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
                    XCTAssertFalse(unconfirmed)
                } catch { XCTAssertTrue(unconfirmed && error is SaveDurabilityWarning, trace.failure(error, at: stage)) }
                let newComposite = KDBXCrypto.compositeKey(password: "new late-unlock key")
                XCTAssertEqual(stored.withLock { $0.composite }, newComposite)
                XCTAssertNil(stored.withLock { $0.express })
                let shown = expectation(description: "old authenticated credentials remain fillable")
                presenter.onSearchViewPresented = { shown.fulfill() }
                resume.signal()
                await fulfillment(of: [shown], timeout: 60)
                let completion = await XCTWaiter.fulfillment(of: [completed, published], timeout: 7)
                let observed = lifecycle.withLock { $0 }
                guard completion == .completed, observed.taskFinished, observed.publicationFinished else {
                    XCTFail("Full unlock/publication completion unproven; waiter=\(completion) taskFinished=\(observed.taskFinished) publicationFinished=\(observed.publicationFinished)")
                    await cleanupAndJoin(at: "normal-completion")
                    return
                }
                XCTAssertEqual(latePublications.withLock { $0 }, 0)
                XCTAssertEqual(stored.withLock { $0.composite }, newComposite)
                XCTAssertNil(stored.withLock { $0.express })
                let search = try XCTUnwrap(presenter.searchView)
                let entry = try XCTUnwrap(search.searchEntries.first { $0.hasPassword && !$0.isExpired() })
                search.onSelect(entry)
                XCTAssertNotNil(presenter.completedCredential)
                if !unconfirmed {
                    stage = "current-registry"
                    let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == database.id })
                    XCTAssertNil(try PendingLocalSaveStore.recovery(for: database.id).keyEvidence)
                    stage = "restore-original"
                    try original.write(to: XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: current, renewBookmark: false)), options: .atomic)
                    stage = "restore-cache"
                    try LocalDatabaseSaver.cacheLocalSnapshot(original, for: current, onFailure: { phase, error in
                        let stored = DatabaseListStore.databases.first { $0.id == current.id }
                        trace.record("restore-cache-" + phase.rawValue + " "
                            + DatabaseListStore.localReferenceEqualityDiagnostic(current, current: stored), error)
                    })
                    let (fresh, freshPresenter) = makeCoordinator()
                    defer { fresh.cleanup() }
                    let freshWrites = OSAllocatedUnfairLock(initialState: 0)
                    fresh.persistLocalQuickUnlockKeys = { keys, _, _ in
                        freshWrites.withLock { $0 += 1 }; stored.withLock { $0.composite = keys.storedKey; $0.express = keys.expressKey }; return true
                    }
                    stage = "restored-unlock"
                    _ = try await unlockDefaultDatabaseAndPresentSearch(fresh, freshPresenter)
                    XCTAssertEqual(freshWrites.withLock { $0 }, 1, "A new read after complete settlement follows main without a permanent witness")
                    XCTAssertEqual(stored.withLock { $0.composite }, KDBXCrypto.compositeKey(password: "testpassword123"))
                    XCTAssertNotNil(stored.withLock { $0.express })
                    fresh.cleanup()
                }
            } catch {
                XCTFail(trace.failure(error, at: stage))
                await cleanupAndJoin(at: stage)
                throw error
            }

        }
    }

    // MARK: - Shared copy freshness (issue #167)

    /// The app opens a bookmarked database from its file, so the picker must
    /// too: a shared copy made before another app changed the file would hide
    /// a credential the app already shows. The Mac extension cannot reach the
    /// app's bookmarks, so there the copy is searched and dated instead.
    func test_unlockBookmarkedDatabase_searchesTheFileRatherThanAnOlderSharedCopy() async throws {
        let bundle = Bundle(for: Self.self)
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let fileData = try KDBXTestFixture.kitchenSink.data(in: bundle)
        try fileData.write(to: XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: database)))
        try writeAtomicallyAndDurably(KDBXTestFixture.test.data(in: bundle), to: DatabaseListStore.cacheLocation(for: database), directoryAnchor: AppGroupContainer.url)

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)

        let titles = searchView.searchEntries.map(\.title)
        #if os(iOS)
        XCTAssertTrue(titles.contains("Router Admin"), "The file's credential must be searchable")
        XCTAssertNil(searchView.sharedCopyDate, "Nothing to date when the file itself was read")
        XCTAssertEqual(
            coordinator.openTimeSHA512,
            FileDigest.sha512(fileData),
            "An AutoFill save must be checked against the file it will overwrite"
        )
        #else
        XCTAssertFalse(titles.contains("Router Admin"))
        XCTAssertNotNil(searchView.sharedCopyDate)
        #endif
    }

    /// When the file cannot be read the shared copy still opens, dated by its
    /// last write so an empty search can say how old it is.
    func test_unlockBookmarkedDatabase_withItsFileGone_opensTheSharedCopyAndDatesIt() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        try FileManager.default.removeItem(at: XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: database)))
        try writeAtomicallyAndDurably(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), to: DatabaseListStore.cacheLocation(for: database), directoryAnchor: AppGroupContainer.url)
        let copyDate = try XCTUnwrap(
            DatabaseListStore.cacheLocation(for: database)
                .resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
        )

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)

        XCTAssertFalse(searchView.searchEntries.isEmpty)
        XCTAssertEqual(searchView.sharedCopyDate, copyDate)
    }

    /// A Files-app Delete leaves the bookmark resolving to the file in the
    /// Trash; that is not the database, so the shared copy opens and is dated.
    func test_unlockBookmarkedDatabase_withItsFileInTheTrash_opensTheSharedCopyAndDatesIt() async throws {
        let bundle = Bundle(for: Self.self)
        let (coordinator, presenter) = makeCoordinator()
        let trashedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(".Trash")
            .appendingPathComponent("default.kdbx")
        try FileManager.default.createDirectory(
            at: trashedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )
        try KDBXTestFixture.kitchenSink.data(in: bundle).write(to: trashedURL)
        let database = try TestDatabaseSupport.makeReference(for: trashedURL)
        DatabaseListStore.testUpsert(database)
        DatabaseListStore.activeAutoFillDatabaseID = database.id
        try writeAtomicallyAndDurably(KDBXTestFixture.test.data(in: bundle), to: DatabaseListStore.cacheLocation(for: database), directoryAnchor: AppGroupContainer.url)

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)

        let titles = searchView.searchEntries.map(\.title)
        XCTAssertFalse(titles.isEmpty)
        XCTAssertFalse(titles.contains("Router Admin"), "The trashed file must not be searched")
        XCTAssertNotNil(searchView.sharedCopyDate)
    }

    /// A save that could not refresh the shared copy leaves none behind, so
    /// the picker cannot list the database as it was before that save (#207).
    /// This test host can read the bookmarked file on both platforms; the Mac
    /// extension cannot, and fails the unlock there instead.
    func test_unlockBookmarkedDatabase_afterASaveThatCouldNotRefreshTheSharedCopy_searchesTheSavedFile() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let database = try seedResolvableDefaultDatabase()
        let originalData = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        try seedDatabaseBytes(originalData, for: database)
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMeta(
            data: originalData,
            password: "testpassword123",
            sessionKey: sessionKey
        )
        let draft = try DatabaseDraft(
            rootGroup: parsed.rootGroup,
            meta: parsed.meta,
            sessionKey: sessionKey
        ).apply(
            .createEntry(
                parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup),
                draft: EntryDraftPayload(title: "Saved After Copy", password: "saved-after-copy")
            )
        )
        var environment = LocalDatabaseSaver.Environment.live
        environment.cacheDatabaseCopy = { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        _ = try await LocalDatabaseSaver.save(
            draft: draft,
            reference: database,
            compositeKey: KDBXCrypto.compositeKey(password: "testpassword123"),
            openTimeSHA512: FileDigest.sha512(originalData),
            kdfPolicy: .mainApp,
            environment: environment
        )

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)

        XCTAssertTrue(
            searchView.searchEntries.map(\.title).contains("Saved After Copy"),
            "The copy from before the save must not be what AutoFill searches"
        )
        XCTAssertNil(searchView.sharedCopyDate)
    }

    /// The extension cannot sync a cloud database, so its copy is only as
    /// current as the app's last sync, and the picker is told when that was.
    func test_cloudRecoveryFailureStillUnlocksAndFillsTheAuthenticatedCacheWithoutPublishingKeys() async throws {
        let bytes = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        for fault in CloudJournalReadFault.allCases {
            let database = try! DatabaseListStore.addCloud(provider: CloudProviderKind.dropbox.rawValue, accountId: "read-recovery",
                file: .init(id: "/\(fault).kdbx", name: "\(fault).kdbx", path: "/\(fault).kdbx", isFolder: false, modifiedDate: nil, size: nil))
            let context = try CloudJournalTestContext(reference: database, base: bytes, payload: bytes)
            try fault.install(in: context)
            DatabaseListStore.activeAutoFillDatabaseID = database.id
            let effects = CloudJournalEffectCounter()
            let (coordinator, presenter) = makeCoordinator()
            coordinator.persistQuickUnlockKeys = { _, _, _ in effects.record(); return true }
            let search = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)
            let entry = try XCTUnwrap(search.searchEntries.first)
            let finished = expectation(description: "Authenticated cached credential fills")
            presenter.onCompleteRequest = { _ in finished.fulfill() }
            try fillBySelectingFromPicker(coordinator, presenter, entry: entry)
            let completion = await XCTWaiter.fulfillment(of: [finished], timeout: 15)
            XCTAssertEqual(completion, .completed)
            XCTAssertEqual(effects.value, 0)
            XCTAssertEqual(try Data(contentsOf: context.cacheURL), bytes)
            XCTAssertFalse(PendingUploadQueue.listMarkers(for: database.id).isEmpty)
            coordinator.cleanup()
        }
    }

    func test_unlockCloudDatabase_datesTheSharedCopyByTheLastSync() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let lastSyncedAt = Date(timeIntervalSince1970: 1_790_000_000)
        let database = DatabaseReference(
            id: UUID(),
            nickname: nil,
            filename: "cloud.kdbx",
            bookmarkData: nil,
            keyFileBookmarkData: nil,
            keyFileFilename: nil,
            isQuickLaunch: false,
            lastOpenedAt: nil,
            addedAt: Date(timeIntervalSince1970: 0),
            colorTag: nil,
            legacyKeychainFilename: nil,
            source: .cloud(
                CloudSyncMetadata(
                    provider: CloudProviderKind.dropbox.rawValue,
                    accountId: "acct-1",
                    fileId: "/Vaults/cloud.kdbx",
                    displayPath: "/Vaults/cloud.kdbx",
                    remoteContentHash: nil,
                    remoteModifiedAt: nil,
                    remoteRev: "rev-1",
                    lastSyncedAt: lastSyncedAt,
                    lastSyncIssue: nil
                )
            )
        )
        DatabaseListStore.testUpsert(database)
        DatabaseListStore.activeAutoFillDatabaseID = database.id
        try DatabaseListStore.cacheDatabaseCopy(KDBXTestFixture.test.data(in: Bundle(for: Self.self)), for: database)

        let searchView = try await unlockDefaultDatabaseAndPresentSearch(coordinator, presenter)

        XCTAssertFalse(searchView.searchEntries.isEmpty)
        XCTAssertEqual(searchView.sharedCopyDate, lastSyncedAt)
    }

    func test_cleanup_forgetsTheSharedCopyDate() {
        let (coordinator, _) = makeCoordinator()
        coordinator.sharedCopyDate = .now

        coordinator.cleanup()

        XCTAssertNil(coordinator.sharedCopyDate)
    }

    // MARK: - Copy verification code on AutoFill (issue #23)

    #if os(iOS)

    func test_copyTOTPOnFill_enabledCopiesCurrentCodeAndStillCompletesFill() throws {
        SettingsService.autoFillCopyTOTP = true
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = try makeGitHubEntryWithTOTP(sessionKey: sessionKey)
        var copiedValues: [String] = []
        coordinator.copyToClipboard = { copiedValues.append($0) }

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        // The code is time-based, so bracket the fill with the codes valid on
        // either side of it; a period rollover mid-test then still matches.
        let totpConfig = try XCTUnwrap(entry.totpConfig)
        let codeBefore = TOTPGenerator.generateCode(config: totpConfig, sessionKey: sessionKey)
        try fillBySelectingFromPicker(coordinator, presenter, entry: entry)
        let codeAfter = TOTPGenerator.generateCode(config: totpConfig, sessionKey: sessionKey)

        let credential = try XCTUnwrap(presenter.completedCredential, "The password fill must still complete")
        XCTAssertEqual(credential.user, "octocat")
        XCTAssertEqual(credential.password, "hunter2")

        XCTAssertEqual(copiedValues.count, 1, "Exactly one clipboard write per fill")
        let copiedCode = try XCTUnwrap(copiedValues.first)
        XCTAssertEqual(copiedCode.count, totpConfig.digits, "Copied code must have the configured digit count")
        XCTAssertTrue(copiedCode.allSatisfy(\.isNumber), "Copied code must be all digits, got \(copiedCode)")
        XCTAssertTrue(
            [codeBefore, codeAfter].contains(copiedCode),
            "Copied code must be the entry's current TOTP code"
        )
        assertCleanedUp(coordinator)
    }

    func test_copyTOTPOnFill_disabledByDefaultCopiesNothing() throws {
        // No explicit write: the setting must be off out of the box.
        XCTAssertFalse(SettingsService.autoFillCopyTOTP, "Copy-on-AutoFill must default to off")

        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = try makeGitHubEntryWithTOTP(sessionKey: sessionKey)
        var copiedValues: [String] = []
        coordinator.copyToClipboard = { copiedValues.append($0) }

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        try fillBySelectingFromPicker(coordinator, presenter, entry: entry)

        XCTAssertNotNil(presenter.completedCredential)
        XCTAssertTrue(copiedValues.isEmpty, "An opted-out fill must never touch the clipboard")
        assertCleanedUp(coordinator)
    }

    func test_copyTOTPOnFill_enabledButEntryHasNoTOTPCopiesNothing() throws {
        SettingsService.autoFillCopyTOTP = true
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let entry = KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )
        var copiedValues: [String] = []
        coordinator.copyToClipboard = { copiedValues.append($0) }

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        try fillBySelectingFromPicker(coordinator, presenter, entry: entry)

        let credential = try XCTUnwrap(presenter.completedCredential, "A code-less entry must still fill")
        XCTAssertEqual(credential.password, "hunter2")
        XCTAssertTrue(copiedValues.isEmpty, "An entry without a verification code has nothing to copy")
        assertCleanedUp(coordinator)
    }

    func test_copyTOTPOnFill_ungeneratableCodeIsSkippedWithoutFailingTheFill() throws {
        SettingsService.autoFillCopyTOTP = true
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        // Secret sealed with a foreign key: generation yields the "------"
        // sentinel, which must be swallowed rather than pasted or thrown.
        let entry = try makeGitHubEntryWithTOTP(
            sessionKey: sessionKey,
            secretSealingKey: SymmetricKey(size: .bits256)
        )
        var copiedValues: [String] = []
        coordinator.copyToClipboard = { copiedValues.append($0) }

        coordinator.serviceIdentifiers = [githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: [entry], sessionKey: sessionKey)

        try fillBySelectingFromPicker(coordinator, presenter, entry: entry)

        let credential = try XCTUnwrap(presenter.completedCredential, "A failed code generation must not fail the fill")
        XCTAssertEqual(credential.password, "hunter2")
        XCTAssertTrue(copiedValues.isEmpty, "The '------' sentinel must never reach the clipboard")
        assertCleanedUp(coordinator)
    }

    // MARK: - Silent-path escalation for copy-on-AutoFill (issue #23)

    // `BiometricService.isAvailable` is false under simulator tests, so
    // `provideCredentialWithoutUserInteraction` always short-circuits to
    // `.userInteractionRequired` before it can reach a fill — the silent path
    // cannot distinguish the escalation from that short-circuit here. The
    // escalation decision itself is `shouldCopyTOTPCode(for:)`, which the
    // silent path consults at both of its completion sites, so it is asserted
    // directly instead.

    func test_shouldCopyTOTPCode_trueOnlyWhenOptedInAndEntryHasCode() throws {
        let (coordinator, _) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let totpEntry = try makeGitHubEntryWithTOTP(sessionKey: sessionKey)
        let plainEntry = KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login"
        )

        SettingsService.autoFillCopyTOTP = false
        XCTAssertFalse(coordinator.shouldCopyTOTPCode(for: totpEntry), "Opted out: no copy, no escalation")
        XCTAssertFalse(coordinator.shouldCopyTOTPCode(for: plainEntry))

        SettingsService.autoFillCopyTOTP = true
        XCTAssertTrue(coordinator.shouldCopyTOTPCode(for: totpEntry), "Opted in with a code: copy and escalate")
        XCTAssertFalse(
            coordinator.shouldCopyTOTPCode(for: plainEntry),
            "A code-less entry keeps the fully silent QuickType path"
        )
    }

    /// A github.com password entry that also carries a verification code, so a
    /// single-match fill exercises the copy alongside the credential handoff.
    /// `secretSealingKey` defaults to the session key; passing a foreign key
    /// makes the code ungeneratable.
    private func makeGitHubEntryWithTOTP(
        sessionKey: SymmetricKey,
        secretSealingKey: SymmetricKey? = nil
    ) throws -> KPEntry {
        KPEntry(
            title: "GitHub",
            username: "octocat",
            password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
            url: "https://github.com/login",
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: secretSealingKey ?? sessionKey)
            )
        )
    }

    #endif

    // MARK: - Helpers

    /// Drives an interactive list request through to a fill. The picker is
    /// always presented now, so tests whose subject is what `completeRequest`
    /// does reach it by selecting the entry rather than by relying on a
    /// single-match shortcut that no longer exists.
    private func fillBySelectingFromPicker(
        _ coordinator: CredentialProviderCoordinator,
        _ presenter: CredentialProviderPresentingSpy,
        entry: KPEntry,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        coordinator.presentPasswordMatchesOrFinish()
        let searchView = try XCTUnwrap(
            presenter.searchView,
            "An interactive list request must present the picker",
            file: file,
            line: line
        )
        searchView.onSelect(entry)
    }

    /// The `test` fixture with its Twitter entry carrying a TOTP secret, a
    /// protected custom field, and one history version.
    private func makeFixtureWithRichTwitterEntry() throws -> Data {
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(
            data: KDBXTestFixture.test.data(in: Bundle(for: Self.self)),
            password: "testpassword123",
            sessionKey: sessionKey
        )
        func enrichTwitter(in group: inout KPGroup) -> Bool {
            if let index = group.entries.firstIndex(where: { $0.title == "Twitter" }) {
                var entry = group.entries[index]
                var older = entry
                older.title = "Twitter (old)"
                entry.history = [older]
                entry.customFields["otp"] = "otpauth://totp/Twitter?secret=JBSWY3DPEHPK3PXP"
                entry.customFields["PIN"] = "4321"
                entry.protectedStringKeys.insert("PIN")
                group.entries[index] = entry
                return true
            }
            return group.groups.indices.contains { enrichTwitter(in: &group.groups[$0]) }
        }
        var root = parsed.rootGroup
        XCTAssertTrue(enrichTwitter(in: &root))
        let data = try KDBXWriter.write(
            rootGroup: root,
            meta: parsed.meta,
            compositeKey: KDBXCrypto.compositeKey(password: "testpassword123"),
            header: parsed.header,
            sessionKey: sessionKey
        )
        let reparsed = try KDBXParser.parse(data: data, password: "testpassword123", sessionKey: sessionKey)
        let twitter = try XCTUnwrap(reparsed.allEntries.first { $0.title == "Twitter" })
        XCTAssertNotNil(twitter.totpConfig, "Precondition: the fixture entry has a code")
        XCTAssertEqual(twitter.history.count, 1)
        return data
    }

    /// The `test` fixture rewritten over an Argon2id header with the given
    /// memory, keyed by a cheap stand-in KDF so no real Argon2 runs.
    private func writeFixture(
        argon2MemoryBytes: UInt64,
        compositeKey: SymmetricKey
    ) throws -> ExpressUnlock.Written {
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(
            data: KDBXTestFixture.test.data(in: Bundle(for: Self.self)),
            password: "testpassword123",
            sessionKey: sessionKey
        )
        var header = parsed.header
        header.kdfParameters = KDBXKeyDerivation.argon2(KDBXKeyDerivation.Argon2Parameters(
            variant: .id,
            iterations: 2,
            memoryBytes: argon2MemoryBytes,
            parallelism: 1,
            salt: Data(repeating: 9, count: 32)
        )).parameters
        return try ExpressUnlock.write(
            draft: DatabaseDraft(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey),
            compositeKey: compositeKey,
            header: header,
            kdfPolicy: .mainApp,
            deriveKey: { compositeKey, kdfParameters, _ in
                var hasher = SHA256()
                compositeKey.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                hasher.update(data: (kdfParameters.bytes("S")) ?? Data())
                return Data(hasher.finalize())
            }
        )
    }

    private func addWebsiteAndWaitForCompletion(
        _ searchView: CredentialProviderPresentingSpy.SearchView,
        entry: KPEntry,
        presenter: CredentialProviderPresentingSpy
    ) async throws {
        let addition = try XCTUnwrap(searchView.urlAddition)
        let finished = expectation(description: "request finished")
        presenter.onCompleteRequest = { _ in finished.fulfill() }
        presenter.onCancelRequest = { _ in finished.fulfill() }
        addition.onAdd(entry)
        await fulfillment(of: [finished], timeout: 60)
    }

    private func configureQuickUnlock(
        _ coordinator: CredentialProviderCoordinator,
        keys: QuickUnlockKeys,
        derivations: DerivationCounter,
        persisted: PersistedQuickUnlockKeys
    ) {
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        coordinator.keyDerivationOverride = derivations.derive
        coordinator.biometricQuickUnlockKeys = { _, _ in keys }
        coordinator.persistLocalQuickUnlockKeys = { keys, _, masterKeyEntered in
            persisted.record(keys, masterKeyEntered: masterKeyEntered)
            return true
        }
        coordinator.persistQuickUnlockKeys = { keys, _, masterKeyEntered in
            persisted.record(keys, masterKeyEntered: masterKeyEntered)
            return true
        }
    }

    /// Quick-unlocks the default database for a request matching nothing, so
    /// the picker presents once the vault is open.
    private func unlockWithBiometricsAndPresentSearch(
        _ coordinator: CredentialProviderCoordinator,
        _ presenter: CredentialProviderPresentingSpy,
        serviceIdentifier: ASCredentialServiceIdentifier = ASCredentialServiceIdentifier(
            identifier: "no-such-service.example",
            type: .domain
        )
    ) async throws {
        coordinator.prepareCredentialList(for: [serviceIdentifier])
        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)

        let searchPresented = expectation(description: "search view presented")
        presenter.onSearchViewPresented = { searchPresented.fulfill() }
        presenter.onUnlockErrorPresented = {
            XCTFail("Unlock must succeed: \(presenter.unlockError?.message ?? "unknown error")")
        }

        prompt.onChooseBiometrics()
        await fulfillment(of: [searchPresented], timeout: 60)
    }

    private func makeCoordinator() -> (CredentialProviderCoordinator, CredentialProviderPresentingSpy) {
        let presenter = CredentialProviderPresentingSpy()
        let coordinator = CredentialProviderCoordinator(presenter: presenter)
        return (coordinator, presenter)
    }

    private func githubServiceIdentifier() -> ASCredentialServiceIdentifier {
        ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)
    }

    /// Registers an AutoFill-enabled database and points the active pointer
    /// at it so identifier-less interactive flows resolve a default database.
    /// Since slice 03 an empty registry presents the no-enabled-databases
    /// empty state instead of the unlock prompt, so cleanup-path tests that
    /// drive the unlock prompt must seed a resolvable default first.
    /// (`defaultAutoFillDatabase` requires the reference to be *registered*;
    /// the pointer alone is not enough, and registration alone is not enough
    /// either because a never-opened reference has `lastOpenedAt == nil`.)
    @discardableResult
    private func seedResolvableDefaultDatabase() throws -> DatabaseReference {
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "default.kdbx")
        )
        DatabaseListStore.testUpsert(reference)
        DatabaseListStore.activeAutoFillDatabaseID = reference.id
        return reference
    }

    /// The default AutoFill database holding `fixture`, with its key file
    /// remembered through a bookmark to a copy in its own temporary folder.
    private func seedKeyFileDefaultDatabase(_ fixture: KDBXTestFixture, bundle: Bundle) throws -> DatabaseReference {
        var reference = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(fixture.data(in: bundle), for: reference)
        let keyFileURL = try makeTemporaryFileURL(name: "database.key")
        try XCTUnwrap(fixture.keyFileData(in: bundle)).write(to: keyFileURL)
        reference.keyFileBookmarkData = try SecurityScopedBookmarkManager.makeBookmarkData(for: keyFileURL, readOnly: true)
        reference.keyFileFilename = keyFileURL.lastPathComponent
        DatabaseListStore.testUpsert(reference)
        return reference
    }

    private func makeTemporaryFileURL(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: nil
        )
        try Data("fixture".utf8).write(to: url)
        return url
    }

    /// Gives a registered database real KDBX bytes in both places the
    /// extension opens one from: its bookmarked file on iOS, the shared copy
    /// on macOS.
    private func seedDatabaseBytes(_ data: Data, for reference: DatabaseReference) throws {
        try data.write(to: XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: reference)))
        try DatabaseListStore.cacheDatabaseCopy(data, for: reference)
    }

    /// Unlocks the default AutoFill database with the fixtures' password for a
    /// request matching nothing, so expanded search can access the whole vault.
    private func unlockDefaultDatabaseAndPresentSearch(
        _ coordinator: CredentialProviderCoordinator,
        _ presenter: CredentialProviderPresentingSpy,
        serviceIdentifier: ASCredentialServiceIdentifier = ASCredentialServiceIdentifier(
            identifier: "no-such-service.example",
            type: .domain
        ),
        password: String = "testpassword123"
    ) async throws -> CredentialProviderPresentingSpy.SearchView {
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        coordinator.prepareCredentialList(for: [serviceIdentifier])
        return try await unlockPreparedRequestAndPresentSearch(coordinator, presenter, password: password)
    }

    private func unlockTextInsertionFixture(
        _ coordinator: CredentialProviderCoordinator,
        _ presenter: CredentialProviderPresentingSpy
    ) async throws -> CredentialProviderPresentingSpy.SearchView {
        let database = try seedResolvableDefaultDatabase()
        try seedDatabaseBytes(KDBXTestFixture.kitchenSink.data(in: Bundle(for: Self.self)), for: database)
        coordinator.memoryBudgetOverride = 512 * 1024 * 1024
        coordinator.persistLocalQuickUnlockKeys = { _, _, _ in true }
        coordinator.prepareTextInsertion()
        return try await unlockPreparedRequestAndPresentSearch(coordinator, presenter)
    }

    private func unlockPreparedRequestAndPresentSearch(
        _ coordinator: CredentialProviderCoordinator,
        _ presenter: CredentialProviderPresentingSpy,
        password: String = "testpassword123"
    ) async throws -> CredentialProviderPresentingSpy.SearchView {
        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()
        let prompt = try XCTUnwrap(presenter.unlockPrompt)

        let searchPresented = expectation(description: "search view presented")
        presenter.onSearchViewPresented = { searchPresented.fulfill() }
        presenter.onUnlockErrorPresented = {
            XCTFail("Unlock must succeed: \(presenter.unlockError?.message ?? "unknown error")")
        }

        prompt.onSubmitPassword(password)
        await fulfillment(of: [searchPresented], timeout: 60)
        presenter.onSearchViewPresented = nil
        return try XCTUnwrap(presenter.searchView)
    }

    /// Registers an AutoFill-participating database in the shared registry.
    /// The bookmarked file holds placeholder bytes, so unlocking it fails —
    /// resolution/switcher tests that need a real unlock seed fixture bytes
    /// through `seedDatabaseBytes(_:for:)`.
    @discardableResult
    private func makeRegisteredDatabase(
        named name: String,
        autoFillEnabled: Bool = true
    ) throws -> DatabaseReference {
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: name),
            autoFillEnabled: autoFillEnabled
        )
        DatabaseListStore.testUpsert(reference)
        return reference
    }

    /// A tapped suggestion, in the shape `CredentialIdentityStoreManager`
    /// publishes password identities.
    private func makePasswordIdentity(recordIdentifier: String?) -> ASPasswordCredentialIdentity {
        ASPasswordCredentialIdentity(
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "https://github.com", type: .URL),
            user: "octocat",
            recordIdentifier: recordIdentifier
        )
    }

    private struct SwitcherScenario {
        let coordinator: CredentialProviderCoordinator
        let presenter: CredentialProviderPresentingSpy
        let databaseA: DatabaseReference
        let databaseB: DatabaseReference
        let entries: [KPEntry]
    }

    /// Registers two AutoFill-enabled databases, seeds an unlocked vault
    /// pinned to the first, and presents the password search view — the
    /// starting position of every switcher-driven test. Database A's vault
    /// holds the two GitHub entries; database B's bookmarked file holds
    /// placeholder bytes, so its unlock fails unless the test seeds fixture
    /// bytes through `seedDatabaseBytes(_:for:)` first.
    private func makePresentedTwoDatabaseSearch(
        serviceIdentifier: ASCredentialServiceIdentifier? = nil
    ) throws -> SwitcherScenario {
        let (coordinator, presenter) = makeCoordinator()
        let databaseA = try makeRegisteredDatabase(named: "switch-a.kdbx")
        let databaseB = try makeRegisteredDatabase(named: "switch-b.kdbx")
        let sessionKey = SymmetricKey(size: .bits256)
        let entries = try makeTwoGitHubEntries(sessionKey: sessionKey)

        coordinator.serviceIdentifiers = [serviceIdentifier ?? githubServiceIdentifier()]
        seedUnlockedVaultState(coordinator, entries: entries, sessionKey: sessionKey)
        coordinator.activeDatabaseReference = databaseA

        coordinator.presentPasswordMatchesOrFinish()

        return SwitcherScenario(
            coordinator: coordinator,
            presenter: presenter,
            databaseA: databaseA,
            databaseB: databaseB,
            entries: entries
        )
    }

    /// Two password entries matching the github.com service identifier —
    /// enough matches that the interactive path presents a picker instead of
    /// auto-completing, so identifier-driven completions are unambiguous.
    private func makeTwoGitHubEntries(sessionKey: SymmetricKey) throws -> [KPEntry] {
        [
            KPEntry(
                title: "GitHub",
                username: "octocat",
                password: try EncryptedValue.encrypt("hunter2", using: sessionKey),
                url: "https://github.com/login"
            ),
            KPEntry(
                title: "GitHub Work",
                username: "worktocat",
                password: try EncryptedValue.encrypt("hunter3", using: sessionKey),
                url: "https://github.com/enterprise"
            ),
        ]
    }

    private func makeTOTPEntry(
        title: String,
        url: String = "https://github.com/login",
        sessionKey: SymmetricKey,
        expired: Bool = false,
        digits: Int = 6
    ) throws -> KPEntry {
        KPEntry(
            title: title,
            url: url,
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: sessionKey),
                digits: digits
            ),
            expires: expired,
            expiryTime: expired ? .distantPast : nil
        )
    }

    /// A passkey entry for relying party `example.com` whose credential ID is
    /// the base64 of "test-credential-id" (shared across entries so identity
    /// lookups can be disambiguated purely by record identifier/user handle).
    private func makePasskeyEntry(
        title: String = "Passkey Entry",
        userHandleBase64: String = "dXNlci1oYW5kbGU",
        privateKey: P256.Signing.PrivateKey,
        sessionKey: SymmetricKey,
        expired: Bool = false
    ) throws -> KPEntry {
        KPEntry(
            title: title,
            url: "https://example.com",
            customFields: [
                PasskeyCredential.credentialIDKey: "dGVzdC1jcmVkZW50aWFsLWlk",
                PasskeyCredential.relyingPartyKey: "example.com",
                PasskeyCredential.usernameKey: "alice@example.com",
                PasskeyCredential.userHandleKey: userHandleBase64,
            ],
            passkeyPrivateKey: try EncryptedValue.encrypt(pemEncode(privateKey), using: sessionKey),
            expires: expired,
            expiryTime: expired ? .distantPast : nil
        )
    }

    private func makePasskeyRequest(
        recordIdentifier: String?,
        credentialID: Data = Data("test-credential-id".utf8),
        userHandle: Data = Data("user-handle".utf8)
    ) -> ASPasskeyCredentialRequest {
        let identity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "example.com",
            userName: "alice@example.com",
            credentialID: credentialID,
            userHandle: userHandle,
            recordIdentifier: recordIdentifier
        )
        return ASPasskeyCredentialRequest(
            credentialIdentity: identity,
            clientDataHash: Data(repeating: 7, count: 32),
            userVerificationPreference: .preferred,
            supportedAlgorithms: [.ES256]
        )
    }

    /// Seed the coordinator with state equivalent to an unlocked vault so that
    /// teardown is observable.
    private func seedUnlockedVaultState(
        _ coordinator: CredentialProviderCoordinator,
        entries: [KPEntry] = [],
        sessionKey: SymmetricKey = SymmetricKey(size: .bits256)
    ) {
        coordinator.parsedEntries = entries
        coordinator.parsedRootGroup = KPGroup(name: "Root")
        coordinator.parsedMeta = KPMeta()
        coordinator.sessionKey = sessionKey
        coordinator.compositeKey = SymmetricKey(data: Data("composite-key".utf8))
        coordinator.openTimeSHA512 = Data("open-sha".utf8)
    }

    private func assertCleanedUp(
        _ coordinator: CredentialProviderCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertNil(coordinator.sessionKey, "session key must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.compositeKey, "composite key must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.openTimeSHA512, "open-time hash must be cleared", file: file, line: line)
        XCTAssertTrue(coordinator.parsedEntries.isEmpty, "parsed entries must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.parsedRootGroup, "parsed root group must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.parsedMeta, "parsed meta must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.parsedFormatVersion, "parsed format version must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.activeDatabaseReference, "active database reference must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.targetRecordIdentifier, "target record identifier must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingPasskeyRequest, "pending passkey request must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingPasskeyRequestParameters, "pending passkey parameters must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingPasskeyRegistrationRequest, "pending passkey registration request must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingPasskeyRegistrationFailureMessage, "pending passkey registration failure must be cleared", file: file, line: line)
        XCTAssertFalse(coordinator.hasPendingOTCRequest, "pending OTC flag must be cleared", file: file, line: line)
        XCTAssertFalse(coordinator.hasPendingOTCListRequest, "pending OTC list flag must be cleared", file: file, line: line)
        XCTAssertFalse(coordinator.hasPendingTextInsertion, "pending text insertion must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingReadOnlyCancellationMessage, "pending read-only message must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingSavePasswordRequestStorage, "pending save request must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingGeneratePasswordsRequestStorage, "pending generate request must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingSwitchPreviousDatabaseReference, "pending switch reference must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingSwitchSearchText, "pending switch search text must be cleared", file: file, line: line)
    }

    /// Encode a P256 private key as PKCS#8 PEM (same shape the passkey
    /// importer produces).
    private func pemEncode(_ key: P256.Signing.PrivateKey) -> String {
        let derData = key.derRepresentation
        let base64 = derData.base64EncodedString(options: .lineLength64Characters)
        return "-----BEGIN PRIVATE KEY-----\n\(base64)\n-----END PRIVATE KEY-----"
    }
}

private final class PersistedQuickUnlockKeys: @unchecked Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: (keys: Optional<QuickUnlockKeys>.none, entered: Optional<Bool>.none))
    var last: QuickUnlockKeys? { storage.withLock { $0.keys } }
    var lastMasterKeyEntered: Bool? { storage.withLock { $0.entered } }
    func record(_ keys: QuickUnlockKeys, masterKeyEntered: Bool) {
        storage.withLock { $0 = (keys, masterKeyEntered) }
    }
}
