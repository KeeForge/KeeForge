// Covers the picker-initiated entry creation route (issue #46): when the
// credential picker offers a create action, what the creator is prefilled
// with, and that saving fills the form instead of completing a save-password
// request. The save mechanics themselves live in CredentialProviderSaveTests.
import AuthenticationServices
import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class CredentialProviderPickerCreationTests: XCTestCase {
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

    // MARK: - When the picker offers creation

    func test_passwordPicker_writableDatabase_offersEntryCreation() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        #if os(iOS)
        XCTAssertNotNil(searchView.onCreateEntry, "A writable database must offer entry creation")
        #else
        XCTAssertNil(searchView.onCreateEntry, "Entry creation is iOS-only")
        #endif
    }

    // `AutoFillEntryCreatorView` and the creation route are `#if os(iOS)`, so
    // the negative picker guards and creation flow below are unreachable in
    // `KeeForgeMacTests` (covered by the Mac branch of the positive control above).
#if os(iOS)

    func test_passwordPicker_readOnlyDatabase_hidesEntryCreation() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference(isReadOnly: true))

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertNil(searchView.onCreateEntry, "A read-only database must not offer entry creation")
    }

    func test_passwordPicker_legacyKDBX31_hidesEntryCreation() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())
        coordinator.parsedFormatVersion = .kdbx3_1

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertNil(
            searchView.onCreateEntry,
            "KDBX 3.1 is read-only in KeeForge, so creation must not be offered"
        )
    }

    func test_passwordPicker_noServiceIdentifier_hidesEntryCreation() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())
        coordinator.serviceIdentifiers = []

        coordinator.presentPasswordMatchesOrFinish()

        let searchView = try XCTUnwrap(presenter.searchView)
        XCTAssertNil(
            searchView.onCreateEntry,
            "Without a service identifier there is nothing to prefill the entry from"
        )
    }

    // MARK: - What the creator is prefilled with

    func test_createEntryAction_presentsCreatorPrefilledFromServiceIdentifier() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())

        coordinator.presentPasswordMatchesOrFinish()
        let createEntry = try XCTUnwrap(presenter.searchView?.onCreateEntry)
        createEntry()

        let creator = try XCTUnwrap(presenter.entryCreator)
        XCTAssertTrue(
            creator.allowsPasswordEditing,
            "The account does not exist yet, so its password must be editable and generatable"
        )
        XCTAssertEqual(creator.initialDraft.title, "github.com")
        XCTAssertEqual(creator.initialDraft.url, "https://github.com")
        XCTAssertTrue(creator.initialDraft.username.isEmpty)
        XCTAssertFalse(
            creator.initialDraft.password.isEmpty,
            "The draft must arrive with a generated password"
        )
    }

    func test_createEntryInvalidatesOldPickerActions() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())
        coordinator.presentPasswordMatchesOrFinish()
        let picker = try XCTUnwrap(presenter.searchView)
        try XCTUnwrap(picker.onCreateEntry)()
        let creator = try XCTUnwrap(presenter.entryCreator)

        picker.onSelect(KPEntry(title: "stale", username: "stale"))
        picker.onCancel()
        XCTAssertNil(presenter.completedCredential)
        XCTAssertNil(presenter.cancelledError)
        XCTAssertNotNil(coordinator.sessionKey)
        creator.onCancel()
        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
    }

    func test_createEntryAction_generatesPassphraseUsingSavedOptions() throws {
        let previous = SettingsService.passwordGeneratorOptions
        defer { SettingsService.passwordGeneratorOptions = previous }
        SettingsService.passwordGeneratorOptions = .init(mode: .passphrase, wordCount: 5, separator: ".")
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())
        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        let password = try XCTUnwrap(presenter.entryCreator).initialDraft.password
        let words = password.components(separatedBy: ".")
        XCTAssertEqual(words.count, 5)
        XCTAssertTrue(words.allSatisfy(Set(PasswordGenerator.passphraseWords).contains))
        try XCTUnwrap(presenter.entryCreator).onCancel()
    }

    func test_createEntryAction_showsTheGroupTheEntryWillBeSavedTo() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())
        let signups = KPGroup(name: "Signups")
        coordinator.parsedRootGroup = KPGroup(name: "Root", groups: [KPGroup(name: "MyDatabase", groups: [signups])])

        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        XCTAssertEqual(try XCTUnwrap(presenter.entryCreator).destinationGroupName, "MyDatabase")

        presenter.entryCreator = nil
        coordinator.activeDatabaseReference?.autoFillDestinationGroupID = signups.id
        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        XCTAssertEqual(try XCTUnwrap(presenter.entryCreator).destinationGroupName, "Signups")
    }

    func test_createEntryAction_cancel_cancelsRequestAndCleansUp() throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())

        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        try XCTUnwrap(presenter.entryCreator).onCancel()

        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
        XCTAssertNil(coordinator.sessionKey, "Cancelling must tear the vault down")
    }

    // MARK: - Saving fills the form

    func test_saveFromCreator_committedWarningDoesNotFillOrCompleteAndCannotResend() async throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())
        var environment = AutoFillSaveCoordinator.Environment.live
        environment.saveDraft = { draft, _, _, _ in
            .committedWithoutConfirmedDurability(.init(savedRootGroup: draft.rootGroup,
                newSHA512: Data("committed-picker".utf8), warningScope: .sharedCopy))
        }
        coordinator.saveEnvironment = environment
        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        let creator = try XCTUnwrap(presenter.entryCreator)
        let outcome = await creator.onSave(EntryDraftPayload(title: "Saved", username: "user", password: "secret"))
        guard case .showWarningAndCancel = outcome else { return XCTFail("Expected terminal warning") }
        XCTAssertEqual(coordinator.openTimeSHA512, Data("committed-picker".utf8))
        XCTAssertNil(presenter.completedCredential)
        XCTAssertFalse(presenter.didCompleteSavePassword)
        creator.onCancel()
        XCTAssertNil(coordinator.sessionKey)
        XCTAssertEqual(presenter.cancelledError?.code, .userCanceled)
    }

    func test_saveFromCreator_missingTitleAndUsername_showsErrorWithoutCompleting() async throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())

        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        let creator = try XCTUnwrap(presenter.entryCreator)

        let outcome = await creator.onSave(
            EntryDraftPayload(title: "", username: "", password: "secret", url: "github.com")
        )

        guard case .showError(let message) = outcome else {
            return XCTFail("Expected an error outcome, got \(outcome)")
        }
        XCTAssertEqual(message, String(localized: "Enter a title or username for this credential."))
        XCTAssertNil(presenter.completedCredential, "Nothing may be filled without a user")
        XCTAssertFalse(presenter.didCompleteSavePassword)
    }

    /// The picker route unlocks the password field, so the generated value can
    /// be cleared. An empty password would persist an entry `hasPassword`
    /// rejects — never published to AutoFill — and fill the form with nothing.
    func test_saveFromCreator_emptyPassword_showsErrorWithoutSavingOrFilling() async throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())

        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        let creator = try XCTUnwrap(presenter.entryCreator)

        let outcome = await creator.onSave(
            EntryDraftPayload(title: "GitHub", username: "octocat", password: "", url: "github.com")
        )

        // The specific message matters: a bare `.showError` would also match a
        // save that failed for unrelated reasons, which is what this seeded
        // vault does anyway, and the test would pass with the guard removed.
        guard case .showError(let message) = outcome else {
            return XCTFail("Expected an error outcome, got \(outcome)")
        }
        XCTAssertEqual(message, String(localized: "Enter a password for this credential."))
        XCTAssertNil(presenter.completedCredential, "An empty password must not be filled")
        XCTAssertFalse(presenter.didCompleteSavePassword)
        XCTAssertNotNil(coordinator.sessionKey, "The vault must stay open so the user can correct the draft")
    }

    func test_saveFromOldCreator_doesNotValidateOrCompleteReplacementRequest() async throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())
        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        let oldCreator = try XCTUnwrap(presenter.entryCreator)
        coordinator.cancelRequest(code: .userCanceled)
        presenter.isPresentationActive = false
        coordinator.prepareCredentialList(for: [])
        seedPickerState(coordinator, reference: makeLocalReference())
        let replacementRootID = coordinator.parsedRootGroup?.id

        let outcome = await oldCreator.onSave(EntryDraftPayload())

        guard case .completed = outcome else {
            return XCTFail("An obsolete creator must not present validation errors, got \(outcome)")
        }
        XCTAssertNil(presenter.completedCredential)
        XCTAssertFalse(presenter.didCompleteSavePassword)
        XCTAssertEqual(presenter.cancelledErrorCodes, [.userCanceled])
        XCTAssertEqual(coordinator.parsedRootGroup?.id, replacementRootID)
        XCTAssertNotNil(coordinator.sessionKey)
        coordinator.cancelRequest(code: .userCanceled)
    }

    func test_saveFromCreator_missingVaultState_showsErrorWithoutCompleting() async throws {
        let (coordinator, presenter) = makeCoordinator()
        seedPickerState(coordinator, reference: makeLocalReference())

        coordinator.presentPasswordMatchesOrFinish()
        try XCTUnwrap(presenter.searchView?.onCreateEntry)()
        let creator = try XCTUnwrap(presenter.entryCreator)

        // The vault is torn down (e.g. a cancelled sibling flow) before save.
        coordinator.sessionKey = nil

        let outcome = await creator.onSave(
            EntryDraftPayload(title: "GitHub", username: "octocat", password: "secret", url: "github.com")
        )

        guard case .showError(let message) = outcome else {
            return XCTFail("Expected an error outcome, got \(outcome)")
        }
        XCTAssertEqual(message, SaveError.saveContextUnavailable.localizedDescription)
        XCTAssertNil(presenter.completedCredential)
    }
#endif

    // MARK: - Helpers

    private func makeCoordinator() -> (CredentialProviderCoordinator, CredentialProviderPresentingSpy) {
        let presenter = CredentialProviderPresentingSpy()
        let coordinator = CredentialProviderCoordinator(presenter: presenter)
        return (coordinator, presenter)
    }

    /// Unlocked vault with no entry matching `github.com`, so
    /// `presentPasswordMatchesOrFinish` lands in the picker rather than
    /// auto-filling a single strict match.
    private func seedPickerState(
        _ coordinator: CredentialProviderCoordinator,
        reference: DatabaseReference
    ) {
        DatabaseListStore.testUpsert(reference)
        coordinator.activeDatabaseReference = reference
        coordinator.serviceIdentifiers = [
            ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)
        ]
        coordinator.parsedEntries = []
        coordinator.parsedRootGroup = KPGroup(name: "Root", groups: [KPGroup(name: "MyDatabase")])
        coordinator.parsedMeta = KPMeta()
        coordinator.parsedFormatVersion = .kdbx4(minor: 0)
        coordinator.sessionKey = SymmetricKey(size: .bits256)
        coordinator.compositeKey = SymmetricKey(data: Data("composite-key".utf8))
        coordinator.openTimeSHA512 = Data("open-sha".utf8)
    }

    private func makeLocalReference(
        id: UUID = UUID(),
        isReadOnly: Bool = false,
        autoFillEnabled: Bool = true
    ) -> DatabaseReference {
        DatabaseReference(
            id: id,
            nickname: nil,
            filename: "local.kdbx",
            bookmarkData: nil,
            keyFileBookmarkData: nil,
            keyFileFilename: nil,
            isQuickLaunch: false,
            lastOpenedAt: nil,
            addedAt: Date(timeIntervalSince1970: 0),
            colorTag: nil,
            legacyKeychainFilename: nil,
            isReadOnly: isReadOnly,
            autoFillEnabled: autoFillEnabled
        )
    }
}
