// Passkey-registration flow tests for `CredentialProviderCoordinator`.
// The coordinator is shared by the iOS and macOS credential-provider shells.
import AuthenticationServices
import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class CredentialProviderRegistrationTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
    }

    override func tearDown() async throws {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        try await super.tearDown()
    }

    // MARK: - Prepare

    func test_prepare_pinsDefaultDatabaseAndDefersUnlock() throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try seedResolvableDefaultDatabase()

        coordinator.prepareInterface(forPasskeyRegistration: makeRegistrationRequest())

        XCTAssertNotNil(coordinator.pendingPasskeyRegistrationRequest)
        XCTAssertEqual(coordinator.activeDatabaseReference?.id, reference.id)
        XCTAssertTrue(coordinator.pendingUnlock)
        XCTAssertFalse(coordinator.pendingNoEnabledDatabasesPresentation)
        XCTAssertNil(coordinator.pendingReadOnlyCancellationMessage)
        XCTAssertNil(coordinator.pendingPasskeyRegistrationFailureMessage)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)
    }

    func test_prepare_wrongRequestType_cancelsFailed() {
        let (coordinator, presenter) = makeCoordinator()

        let passwordRequest = ASPasswordCredentialRequest(
            credentialIdentity: ASPasswordCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: "example.com", type: .domain),
                user: "alice",
                recordIdentifier: nil
            )
        )

        coordinator.prepareInterface(forPasskeyRegistration: passwordRequest)

        XCTAssertEqual(presenter.cancelledError?.code, .failed)
        assertCleanedUp(coordinator)
    }

    func test_prepare_emptyUserNameOrUserHandle_cancelsFailed() {
        for request in [
            makeRegistrationRequest(userName: ""),
            makeRegistrationRequest(userHandle: Data()),
        ] {
            let (coordinator, presenter) = makeCoordinator()

            coordinator.prepareInterface(forPasskeyRegistration: request)

            XCTAssertEqual(presenter.cancelledError?.code, .failed)
            assertCleanedUp(coordinator)
        }
    }

    /// Saved as the entry's username, a reference would resolve to another
    /// entry's value on a later password fill.
    func test_prepare_userNameWithFieldReference_presentsDeferredFailure() throws {
        let (coordinator, presenter) = makeCoordinator()
        try seedResolvableDefaultDatabase()

        coordinator.prepareInterface(
            forPasskeyRegistration: makeRegistrationRequest(userName: "{ref:P@T:Bank}")
        )

        XCTAssertEqual(coordinator.pendingPasskeyRegistrationFailureMessage, String(localized: "This passkey request isn't supported."))
        XCTAssertNil(coordinator.pendingPasskeyRegistrationRequest)
        XCTAssertFalse(coordinator.pendingUnlock)
        XCTAssertNil(presenter.passkeyCreator)
    }

    func test_prepare_nonES256_presentsDeferredFailure_thenCancelsFailed() throws {
        for algorithms: [ASCOSEAlgorithmIdentifier] in [[], [ASCOSEAlgorithmIdentifier(rawValue: -257)]] {
            let (coordinator, presenter) = makeCoordinator()
            try seedResolvableDefaultDatabase()
            presenter.isPresentationActive = false

            coordinator.prepareInterface(
                forPasskeyRegistration: makeRegistrationRequest(supportedAlgorithms: algorithms)
            )

            XCTAssertNotNil(coordinator.pendingPasskeyRegistrationFailureMessage, "Expected rejection for \(algorithms)")
            XCTAssertNil(coordinator.pendingPasskeyRegistrationRequest)
            XCTAssertFalse(coordinator.pendingUnlock)
            XCTAssertTrue(
                presenter.cancelledErrorCodes.isEmpty,
                "The failure must be shown to the user before the request is cancelled"
            )

            presenter.isPresentationActive = true
            coordinator.presentationDidBecomeActive()

            let failure = try XCTUnwrap(presenter.passkeyRegistrationFailure)
            XCTAssertFalse(failure.message.isEmpty)

            failure.onAcknowledge()

            XCTAssertEqual(presenter.cancelledError?.code, .failed)
            assertCleanedUp(coordinator)
        }
    }

    func test_prepare_noEnabledDatabases_presentsDeferredEmptyState_thenCancelsUserCanceled() throws {
        let (coordinator, presenter) = makeCoordinator()
        presenter.isPresentationActive = false

        coordinator.prepareInterface(forPasskeyRegistration: makeRegistrationRequest())

        XCTAssertTrue(coordinator.pendingNoEnabledDatabasesPresentation)
        XCTAssertNil(coordinator.pendingPasskeyRegistrationRequest)
        XCTAssertFalse(coordinator.pendingUnlock)
        XCTAssertTrue(
            presenter.cancelledErrorCodes.isEmpty,
            "Zero enabled databases must defer the empty state, not cancel with .failed"
        )

        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()

        let emptyState = try XCTUnwrap(presenter.noEnabledDatabasesState)
        emptyState.onDismiss()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_prepare_readOnlyDatabase_presentsDeferredReadOnlyNotice_thenCancelsUserCanceled() throws {
        let (coordinator, presenter) = makeCoordinator()
        var reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "readonly.kdbx")
        )
        reference.isReadOnly = true
        DatabaseListStore.testUpsert(reference)
        DatabaseListStore.activeAutoFillDatabaseID = reference.id
        presenter.isPresentationActive = false

        coordinator.prepareInterface(forPasskeyRegistration: makeRegistrationRequest())

        XCTAssertNotNil(coordinator.pendingReadOnlyCancellationMessage)
        XCTAssertNil(coordinator.pendingPasskeyRegistrationRequest)
        XCTAssertFalse(coordinator.pendingUnlock)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)

        presenter.isPresentationActive = true
        coordinator.presentationDidBecomeActive()

        let notice = try XCTUnwrap(presenter.readOnlyNotice)
        notice.onAcknowledge()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    // MARK: - Post-unlock

    func test_afterUnlock_kdbx31_presentsReadOnlyNoticeAndCancels() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedUnlockedVaultState(coordinator)
        coordinator.parsedFormatVersion = .kdbx3_1
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        let notice = try XCTUnwrap(presenter.readOnlyNotice)
        XCTAssertNil(presenter.passkeyCreator, "A KDBX 3.1 vault must not offer the creator")

        notice.onAcknowledge()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_afterUnlock_excludedCredentialMatch_cancelsMatchedExcludedCredential() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let existingEntry = try makePasskeyEntry(
            privateKey: P256.Signing.PrivateKey(),
            sessionKey: sessionKey
        )
        seedUnlockedVaultState(coordinator, entries: [existingEntry], sessionKey: sessionKey)
        coordinator.excludedCredentialIDs = { _ in [Data("test-credential-id".utf8)] }
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        #if os(macOS)
        if #available(macOS 15.0, *) {
            XCTAssertEqual(presenter.cancelledError?.code, .matchedExcludedCredential)
        } else {
            XCTAssertEqual(presenter.cancelledError?.code, .failed)
        }
        #else
        XCTAssertEqual(presenter.cancelledError?.code, .matchedExcludedCredential)
        #endif
        XCTAssertNil(presenter.passkeyCreator)
        assertCleanedUp(coordinator)
    }

    func test_afterUnlock_excludedCredentialNonMatch_presentsCreator() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        let existingEntry = try makePasskeyEntry(
            privateKey: P256.Signing.PrivateKey(),
            sessionKey: sessionKey
        )
        seedUnlockedVaultState(coordinator, entries: [existingEntry], sessionKey: sessionKey)
        coordinator.excludedCredentialIDs = { _ in [Data("some-other-credential-id".utf8)] }
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        XCTAssertNotNil(presenter.passkeyCreator)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)
    }

    func test_afterUnlock_presentsCreatorWithRequestContext() throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx"),
            nickname: "Personal Vault"
        )
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        let creator = try XCTUnwrap(presenter.passkeyCreator)
        XCTAssertEqual(creator.context.relyingPartyIdentifier, "example.com")
        XCTAssertEqual(creator.context.userName, "alice@example.com")
        XCTAssertEqual(creator.context.databaseName, "Personal Vault")
        XCTAssertEqual(creator.context.initialTitle, "example.com")
        #if os(macOS)
        XCTAssertTrue(creator.context.awaitsWriteBack, "The Mac extension cannot write a bookmarked file itself")
        #else
        XCTAssertFalse(creator.context.awaitsWriteBack)
        #endif
    }

    func test_afterUnlock_creatorForADatabaseWithoutABookmarkNeverAwaitsWriteBack() throws {
        let (coordinator, presenter) = makeCoordinator()
        var reference = try TestDatabaseSupport.makeReference(for: makeTemporaryFileURL(name: "app-only.kdbx"))
        reference.bookmarkData = nil
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        XCTAssertFalse(try XCTUnwrap(presenter.passkeyCreator).context.awaitsWriteBack)
    }

    func test_afterUnlock_creatorShowsTheConfiguredDestinationGroup() throws {
        let (coordinator, presenter) = makeCoordinator()
        var reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        let passkeys = KPGroup(name: "Passkeys")
        reference.autoFillDestinationGroupID = passkeys.id
        seedUnlockedVaultState(coordinator)
        coordinator.parsedRootGroup = KPGroup(name: "Root", groups: [KPGroup(name: "MyDatabase", groups: [passkeys])])
        coordinator.activeDatabaseReference = reference
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        XCTAssertEqual(try XCTUnwrap(presenter.passkeyCreator).context.destinationGroupName, "Passkeys")
    }

    func test_creatorCancel_cancelsUserCanceled() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedUnlockedVaultState(coordinator)
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        creator.onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    // MARK: - Save

    func test_save_happyPath_savesEntryThenCompletesRegistration() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        let sessionKey = SymmetricKey(size: .bits256)
        seedUnlockedVaultState(coordinator, sessionKey: sessionKey)
        coordinator.activeDatabaseReference = reference
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(recorder)
        presenter.onCompleteRegistrationRequest = { _ in
            recorder.events.append("completeRegistration")
        }
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        let outcome = await creator.onSave(.newEntry(title: "My Passkey"))

        guard case .completed = outcome else {
            return XCTFail("Expected the save to complete, got \(outcome)")
        }

        // Save-first ordering: the entry is persisted (and the identity store
        // repopulated) BEFORE the credential is handed to the system.
        XCTAssertEqual(recorder.events, ["saveDraft", "populate", "completeRegistration"])
        XCTAssertEqual(recorder.populatedEntryTitles, [["My Passkey"]])

        // The saved entry carries the KPEX passkey fields, with the secret
        // ones protected and the PEM diverted into the sealed private key.
        let entry = try XCTUnwrap(recorder.savedRootGroups.first?.allEntries.first)
        XCTAssertEqual(entry.title, "My Passkey")
        XCTAssertEqual(entry.username, "alice@example.com")
        XCTAssertEqual(entry.url, "https://example.com")
        XCTAssertEqual(entry.customFields[PasskeyCredential.relyingPartyKey], "example.com")
        XCTAssertEqual(entry.customFields[PasskeyCredential.usernameKey], "alice@example.com")
        XCTAssertEqual(
            entry.customFields[PasskeyCredential.userHandleKey],
            base64URLEncode(Data("user-handle".utf8))
        )
        let storedCredentialIDField = try XCTUnwrap(entry.customFields[PasskeyCredential.credentialIDKey])
        XCTAssertNil(
            entry.customFields[PasskeyCredential.privateKeyPEMKey],
            "The PEM must be diverted out of the stored custom fields"
        )
        XCTAssertNotNil(entry.passkeyPrivateKey)
        XCTAssertEqual(
            entry.protectedStringKeys,
            [
                PasskeyCredential.credentialIDKey,
                PasskeyCredential.privateKeyPEMKey,
                PasskeyCredential.userHandleKey,
            ]
        )

        // The entry round-trips as a usable passkey credential whose PEM
        // parses into a P-256 signing key.
        let storedPasskey = try XCTUnwrap(entry.passkeyCredential)
        let storedPrivateKey = try PasskeyCrypto.privateKey(
            fromPEM: storedPasskey.privateKeyPEM(using: sessionKey)
        )

        // The completed registration credential matches the stored entry.
        let credential = try XCTUnwrap(presenter.completedRegistration)
        XCTAssertEqual(credential.relyingParty, "example.com")
        XCTAssertEqual(credential.clientDataHash, Data(repeating: 7, count: 32))
        let storedCredentialID = try XCTUnwrap(base64URLDecode(storedCredentialIDField))
        XCTAssertEqual(storedCredentialID.count, 32)
        XCTAssertEqual(credential.credentialID, storedCredentialID)

        // The attestation object embeds authenticator data for the relying
        // party: rpIdHash, our credential ID, and the stored key's public
        // coordinates.
        let rpIdHash = Data(SHA256.hash(data: Data("example.com".utf8)))
        XCTAssertNotNil(credential.attestationObject.range(of: rpIdHash))
        XCTAssertNotNil(credential.attestationObject.range(of: storedCredentialID))
        let publicKeyX = Data(storedPrivateKey.publicKey.x963Representation.dropFirst(1).prefix(32))
        XCTAssertNotNil(credential.attestationObject.range(of: publicKeyX))

        assertCleanedUp(coordinator)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty)
    }

    func test_save_committedWarningRetainsInstalledStateWithoutCompletingRegistration() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(
            recorder,
            saveDraft: { [recorder] draft, _, _, _ in
                recorder.events.append("saveDraft")
                return .committedWithoutConfirmedDurability(.init(savedRootGroup: draft.rootGroup,
                    newSHA512: Data("installed-warning-sha".utf8)))
            }
        )
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        let outcome = await creator.onSave(.newEntry(title: "My Passkey"))

        guard case .showWarningAndCancel(let message) = outcome else {
            return XCTFail("Expected the committed warning, got \(outcome)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(presenter.completedRegistration, "A warning must not complete the registration")
        XCTAssertTrue(recorder.populatedEntryTitles.isEmpty)
        XCTAssertEqual(coordinator.openTimeSHA512, Data("installed-warning-sha".utf8))
        XCTAssertNotNil(coordinator.parsedRootGroup?.allEntries.first { $0.title == "My Passkey" })

        // The creator's warning alert cancels on dismissal.
        creator.onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_save_conflict_returnsWarningAndCancelOutcome() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(
            recorder,
            saveDraft: { [recorder] _, _, _, _ in
                recorder.events.append("saveDraft")
                return .conflict
            }
        )
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        let outcome = await creator.onSave(.newEntry(title: "My Passkey"))

        guard case .showWarningAndCancel(let message) = outcome else {
            return XCTFail("Expected the conflict warning, got \(outcome)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertNil(presenter.completedRegistration, "A conflicted save must not complete the registration")
        XCTAssertTrue(recorder.populatedEntryTitles.isEmpty)

        // The creator's warning alert cancels on dismissal.
        creator.onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_save_error_returnsErrorOutcome_withoutCompleting() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(
            recorder,
            saveDraft: { _, _, _, _ in
                throw SaveError.databaseLocationUnavailable
            }
        )
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        let outcome = await creator.onSave(.newEntry(title: "My Passkey"))

        guard case .showError = outcome else {
            return XCTFail("Expected the error outcome, got \(outcome)")
        }
        XCTAssertNil(presenter.completedRegistration)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty, "The user decides via the alert; nothing auto-cancels")

        // Dismissing the sheet afterwards cancels and cleans up.
        creator.onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        assertCleanedUp(coordinator)
    }

    func test_save_duringUploadAttempt_explainsAndSavesWhenTriedAgain() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(
            recorder,
            saveDraft: { [recorder] draft, _, _, _ in
                recorder.events.append("saveDraft")
                guard recorder.events.filter({ $0 == "saveDraft" }).count > 1 else {
                    throw LocalSaveBeforeReplacementFailure(underlying: CloudUploadInProgress())
                }
                return .saved(.init(savedRootGroup: draft.rootGroup, newSHA512: Data("new-sha".utf8)))
            }
        )
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()
        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        let refused = await creator.onSave(.newEntry(title: "My Passkey"))

        guard case .showError(let message) = refused else {
            return XCTFail("Expected the upload explanation, got \(refused)")
        }
        XCTAssertEqual(message, String(localized: "KeeForge is still uploading an earlier change to this database. Try again in a moment. If this message keeps appearing, open KeeForge."))
        XCTAssertNil(presenter.completedRegistration)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty, "The creator stays open so Save can be tried again")

        guard case .completed = await creator.onSave(.newEntry(title: "My Passkey")) else {
            return XCTFail("Expected the retry to complete the registration")
        }
        XCTAssertNotNil(presenter.completedRegistration)
        XCTAssertEqual(recorder.events.filter { $0 == "saveDraft" }.count, 2)
    }

    func test_save_finishesAfterCancellation_doesNotRestoreClearedVault() async throws {
        try await assertLateSaveIsIgnored(startsReplacementRequest: false)
    }

    func test_save_finishesDuringReplacementRequest_doesNotCompleteOrOverwriteIt() async throws {
        try await assertLateSaveIsIgnored(startsReplacementRequest: true)
    }

    func test_save_failsDuringReplacementRequest_doesNotShowObsoleteError() async throws {
        try await assertLateSaveIsIgnored(startsReplacementRequest: true, fails: true)
    }

    func test_save_oldCreatorCallback_doesNotSaveIntoReplacementVault() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try seedResolvableDefaultDatabase()
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(recorder)
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()
        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let oldCreator = try XCTUnwrap(presenter.passkeyCreator)

        presenter.isPresentationActive = false
        coordinator.prepareCredentialList(for: [])
        let replacementRoot = KPGroup(name: "Replacement")
        seedUnlockedVaultState(coordinator)
        coordinator.parsedRootGroup = replacementRoot
        coordinator.activeDatabaseReference = reference

        let outcome = await oldCreator.onSave(.newEntry(title: "Old Passkey"))

        guard case .completed = outcome else {
            return XCTFail("An obsolete callback must not present an alert, got \(outcome)")
        }
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertNil(presenter.completedRegistration)
        XCTAssertEqual(coordinator.parsedRootGroup?.id, replacementRoot.id)
        XCTAssertNotNil(coordinator.sessionKey)
        coordinator.cancelRequest(code: .userCanceled)
    }

    // MARK: - Adding to an existing entry

    func test_afterUnlock_offersEntriesWithoutPasskeyData_matchesFirst() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        seedUnlockedVaultState(coordinator, sessionKey: sessionKey)
        let matching = KPEntry(title: "Example", username: "alice", url: "https://example.com/login")
        let unrelated = KPEntry(title: "No website or password")
        let binned = KPEntry(title: "Binned", url: "https://example.com")
        let hidden = KPEntry(title: "Hidden", url: "https://example.com")
        let bin = KPGroup(name: "Recycle Bin", entries: [binned])
        let hiddenGroup = KPGroup(name: "Hidden", entries: [hidden], searchingEnabled: .disabled)
        coordinator.parsedRootGroup = KPGroup(
            name: "Root",
            entries: [],
            groups: [
                KPGroup(name: "MyDatabase", entries: [
                    matching,
                    unrelated,
                    try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey),
                    KPEntry(
                        title: "Incomplete passkey",
                        url: "https://example.com",
                        customFields: [PasskeyCredential.relyingPartyKey: "example.com"]
                    ),
                    KPEntry(
                        title: "Private key only",
                        url: "https://example.com",
                        passkeyPrivateKey: try EncryptedValue.encrypt("unreadable", using: sessionKey)
                    ),
                ]),
                hiddenGroup,
                bin,
            ],
            recycleBinUUID: bin.id
        )
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        let choices = try XCTUnwrap(presenter.passkeyCreator?.context.existingEntries)
        XCTAssertEqual(choices.matches.map(\.id), [matching.id])
        XCTAssertTrue(choices.possibleMatches.isEmpty)
        XCTAssertEqual(choices.allEntries.map(\.id), [matching.id, unrelated.id])
    }

    func test_afterUnlock_relatedHostIsOnlyAPossibleMatch() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedUnlockedVaultState(coordinator)
        let related = KPEntry(title: "Accounts", url: "https://accounts.example.com")
        seedEntries([related, KPEntry(title: "Lookalike", url: "https://example.com.evil.test")], in: coordinator)
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        let choices = try XCTUnwrap(presenter.passkeyCreator?.context.existingEntries)
        XCTAssertTrue(choices.matches.isEmpty)
        XCTAssertEqual(choices.possibleMatches.map(\.id), [related.id])
        XCTAssertEqual(choices.allEntries.count, 2)
    }

    func test_afterUnlock_withoutAnEligibleEntry_offersOnlyANewEntry() throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        seedUnlockedVaultState(coordinator, sessionKey: sessionKey)
        seedEntries([try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey)], in: coordinator)
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()

        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        XCTAssertNil(try XCTUnwrap(presenter.passkeyCreator).context.existingEntries)
    }

    func test_saveToExistingEntry_addsOnlyThePasskeyThenCompletesRegistration() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        seedUnlockedVaultState(coordinator, sessionKey: sessionKey)
        coordinator.activeDatabaseReference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        let original = KPEntry(
            title: "Bank",
            username: "alice",
            password: try EncryptedValue.encrypt("fake-password", using: sessionKey),
            url: "https://unrelated.test",
            notes: "Keep me",
            customFields: ["PIN": "0000", "Region": "EU"],
            protectedStringKeys: ["PIN", "Notes"]
        )
        let other = KPEntry(title: "Other")
        seedEntries([original, other], in: coordinator)
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(recorder)
        presenter.onCompleteRegistrationRequest = { _ in recorder.events.append("completeRegistration") }
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()
        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        guard case .completed = await creator.onSave(.existingEntry(id: original.id)) else {
            return XCTFail("Expected the save to complete")
        }

        XCTAssertEqual(recorder.events, ["saveDraft", "populate", "completeRegistration"])
        let savedEntries = try XCTUnwrap(recorder.savedRootGroups.first).allEntries
        XCTAssertEqual(savedEntries.map(\.id), [original.id, other.id], "No entry is created")
        let saved = try XCTUnwrap(savedEntries.first)
        XCTAssertEqual(saved.title, "Bank")
        XCTAssertEqual(saved.username, "alice")
        XCTAssertEqual(try saved.password.decrypt(using: sessionKey), "fake-password")
        XCTAssertEqual(saved.url, "https://unrelated.test")
        XCTAssertTrue(saved.additionalURLs.isEmpty, "The site must not start matching the entry's password")
        XCTAssertEqual(saved.notes, "Keep me")
        XCTAssertEqual(saved.customFields["PIN"], "0000")
        XCTAssertEqual(saved.customFields["Region"], "EU")
        XCTAssertEqual(saved.customFields[PasskeyCredential.usernameKey], "alice@example.com")
        XCTAssertNil(saved.customFields[PasskeyCredential.privateKeyPEMKey])
        XCTAssertEqual(saved.protectedStringKeys, [
            "PIN", "Notes",
            PasskeyCredential.credentialIDKey,
            PasskeyCredential.privateKeyPEMKey,
            PasskeyCredential.userHandleKey,
        ])
        XCTAssertEqual(saved.history.count, 1)
        XCTAssertNil(saved.history.first?.passkeyPrivateKey)
        XCTAssertEqual(saved.passkeyCredential?.credentialIDData, presenter.completedRegistration?.credentialID)
        assertCleanedUp(coordinator)
    }

    func test_saveToExistingEntry_thatStoresAPasskey_isRefusedWithoutSaving() async throws {
        let (coordinator, presenter) = makeCoordinator()
        let sessionKey = SymmetricKey(size: .bits256)
        seedUnlockedVaultState(coordinator, sessionKey: sessionKey)
        coordinator.activeDatabaseReference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        let withPasskey = try makePasskeyEntry(privateKey: P256.Signing.PrivateKey(), sessionKey: sessionKey)
        seedEntries([withPasskey, KPEntry(title: "Login")], in: coordinator)
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(recorder)
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()
        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)

        for id in [withPasskey.id, UUID()] {
            guard case .showError = await creator.onSave(.existingEntry(id: id)) else {
                return XCTFail("Expected a refusal")
            }
        }

        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertNil(presenter.completedRegistration)
        XCTAssertTrue(presenter.cancelledErrorCodes.isEmpty, "The creator stays open for another choice")
    }

    func test_saveToExistingEntry_conflict_doesNotCompleteOrChangeTheOpenTree() async throws {
        let (coordinator, presenter) = makeCoordinator()
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "target.kdbx")
        )
        let entry = KPEntry(title: "Login", url: "https://example.com")
        seedEntries([entry], in: coordinator)
        let recorder = Recorder()
        coordinator.saveEnvironment = makeRecordingEnvironment(recorder, saveDraft: { _, _, _, _ in .conflict })
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()
        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())

        let outcome = await (try XCTUnwrap(presenter.passkeyCreator)).onSave(.existingEntry(id: entry.id))

        guard case .showWarningAndCancel = outcome else {
            return XCTFail("Expected the conflict warning, got \(outcome)")
        }
        XCTAssertNil(presenter.completedRegistration)
        XCTAssertTrue(recorder.populatedEntryTitles.isEmpty)
        XCTAssertEqual(coordinator.parsedRootGroup?.allEntries.first?.hasPasskey, false)
    }

    // MARK: - Helpers

    private func seedEntries(_ entries: [KPEntry], in coordinator: CredentialProviderCoordinator) {
        coordinator.parsedRootGroup = KPGroup(name: "Root", groups: [KPGroup(name: "MyDatabase", entries: entries)])
        coordinator.parsedEntries = entries
    }

    private func assertLateSaveIsIgnored(
        startsReplacementRequest: Bool,
        fails: Bool = false
    ) async throws {
        let (coordinator, presenter) = makeCoordinator()
        let reference = try seedResolvableDefaultDatabase()
        seedUnlockedVaultState(coordinator)
        coordinator.activeDatabaseReference = reference
        let recorder = Recorder()
        let gate = SaveGate()
        let saveStarted = expectation(description: "save suspended")
        coordinator.saveEnvironment = makeRecordingEnvironment(
            recorder,
            saveDraft: { draft, _, _, _ in
                await gate.wait(started: saveStarted)
                if fails { throw SaveError.databaseLocationUnavailable }
                recorder.events.append("saveDraft")
                recorder.savedRootGroups.append(draft.rootGroup)
                return .saved(AutoFillSaveCoordinator.SaveOutcome(
                    savedRootGroup: draft.rootGroup,
                    newSHA512: Data("old-save-sha".utf8)
                ))
            }
        )
        coordinator.pendingPasskeyRegistrationRequest = makeRegistrationRequest()
        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)
        let saveTask = Task { await creator.onSave(.newEntry(title: "Old Passkey")) }
        await fulfillment(of: [saveStarted], timeout: 2)

        coordinator.cancelRequest(code: .userCanceled)
        assertCleanedUp(coordinator)
        let replacementRoot = KPGroup(name: "Replacement")
        let replacementHash = Data("replacement-sha".utf8)
        if startsReplacementRequest {
            presenter.isPresentationActive = false
            coordinator.prepareCredentialList(for: [])
            seedUnlockedVaultState(coordinator)
            coordinator.activeDatabaseReference = reference
            coordinator.parsedRootGroup = replacementRoot
            coordinator.openTimeSHA512 = replacementHash
        }

        await gate.resume()
        let outcome = await saveTask.value

        guard case .completed = outcome else {
            return XCTFail("An obsolete save must not present an alert, got \(outcome)")
        }
        XCTAssertNil(presenter.completedRegistration)
        XCTAssertEqual(presenter.cancelledErrorCodes, [.userCanceled])
        if fails {
            XCTAssertTrue(recorder.savedRootGroups.isEmpty)
        } else {
            XCTAssertEqual(recorder.events, ["saveDraft", "populate"])
            XCTAssertNotNil(recorder.savedRootGroups.first?.allEntries.first?.passkeyCredential)
        }
        if startsReplacementRequest {
            XCTAssertEqual(coordinator.parsedRootGroup?.id, replacementRoot.id)
            XCTAssertEqual(coordinator.openTimeSHA512, replacementHash)
            XCTAssertNotNil(coordinator.sessionKey)
            coordinator.cancelRequest(code: .userCanceled)
        } else {
            assertCleanedUp(coordinator)
        }
    }

    private actor SaveGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var isResumed = false

        func wait(started: XCTestExpectation) async {
            guard !isResumed else { return }
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                started.fulfill()
            }
        }

        func resume() {
            isResumed = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func makeCoordinator() -> (CredentialProviderCoordinator, CredentialProviderPresentingSpy) {
        let presenter = CredentialProviderPresentingSpy()
        let coordinator = CredentialProviderCoordinator(presenter: presenter)
        return (coordinator, presenter)
    }

    private func makeRegistrationRequest(
        supportedAlgorithms: [ASCOSEAlgorithmIdentifier] = [.ES256],
        userName: String = "alice@example.com",
        userHandle: Data = Data("user-handle".utf8)
    ) -> ASPasskeyCredentialRequest {
        let identity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "example.com",
            userName: userName,
            credentialID: Data(),
            userHandle: userHandle,
            recordIdentifier: nil
        )
        return ASPasskeyCredentialRequest(
            credentialIdentity: identity,
            clientDataHash: Data(repeating: 7, count: 32),
            userVerificationPreference: .preferred,
            supportedAlgorithms: supportedAlgorithms
        )
    }

    @discardableResult
    private func seedResolvableDefaultDatabase() throws -> DatabaseReference {
        let reference = try TestDatabaseSupport.makeReference(
            for: makeTemporaryFileURL(name: "default.kdbx")
        )
        DatabaseListStore.testUpsert(reference)
        DatabaseListStore.activeAutoFillDatabaseID = reference.id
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

    /// An existing passkey entry for relying party `example.com` whose
    /// credential ID is the base64url of "test-credential-id".
    private func makePasskeyEntry(
        privateKey: P256.Signing.PrivateKey,
        sessionKey: SymmetricKey
    ) throws -> KPEntry {
        KPEntry(
            title: "Existing Passkey",
            url: "https://example.com",
            customFields: [
                PasskeyCredential.credentialIDKey: "dGVzdC1jcmVkZW50aWFsLWlk",
                PasskeyCredential.relyingPartyKey: "example.com",
                PasskeyCredential.usernameKey: "alice@example.com",
                PasskeyCredential.userHandleKey: "dXNlci1oYW5kbGU",
            ],
            passkeyPrivateKey: try EncryptedValue.encrypt(privateKey.pemRepresentation, using: sessionKey)
        )
    }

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
        XCTAssertNil(coordinator.pendingPasskeyRegistrationRequest, "pending registration request must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingPasskeyRegistrationFailureMessage, "pending registration failure must be cleared", file: file, line: line)
        XCTAssertNil(coordinator.pendingReadOnlyCancellationMessage, "pending read-only message must be cleared", file: file, line: line)
        XCTAssertFalse(coordinator.pendingNoEnabledDatabasesPresentation, "pending empty state must be cleared", file: file, line: line)
    }

    private final class Recorder: @unchecked Sendable {
        var events: [String] = []
        var savedRootGroups: [KPGroup] = []
        var populatedEntryTitles: [[String]] = []
    }

    private func makeRecordingEnvironment(
        _ recorder: Recorder,
        saveDraft: (@Sendable (DatabaseDraft, DatabaseReference, SymmetricKey, Data) async throws -> AutoFillSaveCoordinator.SaveResult)? = nil
    ) -> AutoFillSaveCoordinator.Environment {
        AutoFillSaveCoordinator.Environment(
            generatePassword: { "unused" },
            saveDraft: saveDraft ?? { [recorder] draft, _, _, _ in
                recorder.events.append("saveDraft")
                recorder.savedRootGroups.append(draft.rootGroup)
                return .saved(
                    AutoFillSaveCoordinator.SaveOutcome(
                        savedRootGroup: draft.rootGroup,
                        newSHA512: Data("new-sha".utf8)
                    )
                )
            },
            populateCredentialStore: { [recorder] _, entries in
                recorder.events.append("populate")
                recorder.populatedEntryTitles.append(entries.map(\.title))
            }
        )
    }
}
