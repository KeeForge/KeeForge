import AuthenticationServices
import CryptoKit
import LocalAuthentication
import os
import Security
import SwiftUI
import XCTest
import KDBXKit
import KDBXXML
import RemoteFileTransports
@testable import KeeForge

@MainActor
final class DatabaseViewModelTests: XCTestCase {
    func testMasterKeyCompositionIsUnknownAfterCompositeKeyOnlyUnlock() async throws {
        let key = try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil)
        let vm = try makeViewModel(biometricCompositeKeyOperation: { _, _ in QuickUnlockKeys(storedKey: key) })
        await vm.unlock(password: fixturePassword)
        XCTAssertNotNil(vm.masterKeyComposition)
        vm.lock()
        _ = await vm.unlockWithBiometrics()
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNil(vm.masterKeyComposition)
        vm.lock()
    }

    func testMasterKeyCompositionTracksKeyOnlyAndCombinedUnlockAndClearsOnLock() async throws {
        let vm = try makeViewModel(reference: makeIconManagementReference())
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.masterKeyComposition, .init(hasPassword: true, hasKeyFile: false))
        let keyFile = Data(repeating: 0x42, count: 32)
        for password in ["", "combined-password"] {
            try await vm.changeMasterKey(newPassword: password.isEmpty ? nil : password,
                newKeyFileData: keyFile, newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            let expected = DatabaseViewModel.MasterKeyComposition(hasPassword: !password.isEmpty, hasKeyFile: true)
            XCTAssertEqual(vm.masterKeyComposition, expected)
            vm.lock()
            XCTAssertNil(vm.masterKeyComposition)
            await vm.unlock(password: password, keyFileData: keyFile)
            XCTAssertEqual(vm.state, .unlocked)
            XCTAssertEqual(vm.masterKeyComposition, expected)
        }
        vm.lock()
        XCTAssertNil(vm.masterKeyComposition)
    }

    func testAKeyFileClearedByAMasterKeyChangeIsNotRequiredAgainByTheNextChange() async throws {
        let vm = try makeViewModel(reference: makeIconManagementReference())
        let keyFile = Data(repeating: 0x42, count: 32)
        await vm.unlock(password: fixturePassword)
        try await vm.changeMasterKey(newPassword: "p1", newKeyFileData: keyFile, newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        vm.lock()
        await vm.unlock(password: "p1", keyFileData: keyFile)
        XCTAssertEqual(vm.sessionKeyFileData, keyFile)

        try await vm.changeMasterKey(newPassword: "p2", newKeyFileData: nil, newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        XCTAssertNil(vm.sessionKeyFileData)

        let sheet = MasterKeyChangeViewModel(
            currentKeyFileFilename: vm.databaseReference.keyFileFilename,
            currentKeyFileBookmarkData: vm.databaseReference.keyFileBookmarkData,
            sessionKeyFileData: vm.sessionKeyFileData,
            loadCurrentKeyFile: { nil },
            changeOperation: { password, data, bookmark, filename in
                try await vm.changeMasterKey(newPassword: password, newKeyFileData: data,
                    newKeyFileBookmarkData: bookmark, newKeyFileFilename: filename)
            }
        )
        XCTAssertFalse(sheet.hasEffectiveKeyFile)
        sheet.newPassword = "p3"
        sheet.confirmPassword = "p3"
        let changed = await sheet.performChange()
        XCTAssertTrue(changed)
        vm.lock()
        await vm.unlock(password: "p3")
        XCTAssertEqual(vm.state, .unlocked)
        vm.lock()
    }

    func testCustomIconRenameDeleteSaveReopenAndNoOp() async throws {
        let vm = try makeViewModel(reference: makeIconManagementReference())
        await vm.unlock(password: fixturePassword)
        let id = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first?.id)
        let uuid = UUID()
        try vm.applyEntryEdit(.addEntryCustomIcon(entryID: id, iconUUID: uuid, imageData: Data([1, 2, 3])))
        try vm.renameCustomIcon(uuid, name: "  Site & <Icon> 🗝\rName  ")
        XCTAssertEqual(vm.customIcons.first { $0.id == uuid }?.name, "Site & <Icon> 🗝\rName")
        try await vm.save()
        try await vm.reloadDiscardingDraft()
        XCTAssertEqual(vm.customIcons.first { $0.id == uuid }?.name, "Site & <Icon> 🗝\rName")
        try vm.renameCustomIcon(uuid, name: "Site & <Icon> 🗝\rName")
        XCTAssertFalse(vm.isDirty)
        try vm.deleteCustomIcon(uuid)
        XCTAssertFalse(vm.customIcons.contains { $0.id == uuid })
        XCTAssertNil(vm.entry(withID: id)?.customIconUUID)
        try await vm.save()
        try await vm.reloadDiscardingDraft()
        XCTAssertFalse(vm.customIcons.contains { $0.id == uuid })
        XCTAssertNil(vm.entry(withID: id)?.customIconUUID)
        vm.lock()
        XCTAssertThrowsError(try vm.renameCustomIcon(uuid, name: "Stale"))
        XCTAssertThrowsError(try vm.deleteCustomIcon(uuid))
    }

    func testFailedCustomIconSaveKeepsTheEditForRetry() async throws {
        actor Attempts {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let attempts = Attempts()
        let vm = try makeViewModel(reference: makeIconManagementReference(), localSaveOperation: { draft, reference, key, hash, reconciled, newKey, settings in
            if await attempts.next() == 2 { throw CocoaError(.fileWriteNoPermission) }
            return try await LocalDatabaseSaver.save(
                draft: draft, reference: reference, compositeKey: key, openTimeSHA512: hash,
                reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings
            )
        })
        await vm.unlock(password: fixturePassword)
        let id = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first?.id)
        let uuid = UUID()
        try vm.applyEntryEdit(.addEntryCustomIcon(entryID: id, iconUUID: uuid, imageData: Data([1])))
        try await vm.save()
        try vm.renameCustomIcon(uuid, name: "Retry Name")
        await vm.saveHandlingError()
        XCTAssertNotNil(vm.saveError)
        XCTAssertTrue(vm.isDirty)
        XCTAssertEqual(vm.customIcons.first { $0.id == uuid }?.name, "Retry Name")
        let count = vm.draft?.pendingEdits.count
        try vm.renameCustomIcon(uuid, name: "Retry Name")
        XCTAssertEqual(vm.draft?.pendingEdits.count, count)
        try await vm.save()
        try await vm.reloadDiscardingDraft()
        XCTAssertEqual(vm.customIcons.first { $0.id == uuid }?.name, "Retry Name")
        XCTAssertFalse(vm.isDirty)
    }

    func testCustomIconManagementRejectsReadOnlySessionsAndInvalidNames() async throws {
        let vm = try makeViewModel(reference: makeIconManagementReference())
        await vm.unlock(password: fixturePassword)
        let id = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first?.id)
        let uuid = UUID()
        try vm.applyEntryEdit(.addEntryCustomIcon(entryID: id, iconUUID: uuid, imageData: Data([1])))
        try await vm.save()
        XCTAssertThrowsError(try vm.renameCustomIcon(uuid, name: "Bad\u{0}"))
        XCTAssertFalse(vm.isDirty)
        DatabaseListStore.testUpsert(vm.databaseReference)
        vm.setReadOnly(true)
        XCTAssertTrue(vm.isReadOnly)
        XCTAssertThrowsError(try vm.renameCustomIcon(uuid, name: "Blocked")) { error in
            guard case SaveError.databaseIsReadOnly = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertThrowsError(try vm.deleteCustomIcon(uuid)) { error in
            guard case SaveError.databaseIsReadOnly = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertFalse(vm.isDirty)
    }

    private func makeIconManagementReference() throws -> DatabaseReference {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent("icons.kdbx")
        try FileManager.default.copyItem(at: fixtureURL(), to: copy)
        let reference = try TestDatabaseSupport.makeReference(for: copy)
        DatabaseListStore.testUpsert(reference)
        return reference
    }

    private let fixturePassword = "testpassword123"

    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
        await resetCredentialIdentityStoreState()
    }

    override func tearDown() async throws {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
        await resetCredentialIdentityStoreState()
        if let fixtureCopyDirectory {
            try? FileManager.default.removeItem(at: fixtureCopyDirectory)
        }
        try await super.tearDown()
    }

    func testInitialStateIsLockedWithSavedDatabaseReference() throws {
        let vm = try makeViewModel()

        XCTAssertState(vm.state, is: .locked)
        XCTAssertTrue(vm.hasSavedFile)
        XCTAssertFalse(vm.canUseBiometrics)
        XCTAssertEqual(vm.lockCycleID, 0)
        XCTAssertTrue(vm.searchResults.isEmpty)
    }

    func testBiometricAutoUnlockPolicyDisablesLifecyclePromptsOnCompatibilityPlatforms() {
        XCTAssertFalse(BiometricAutoUnlockPolicy.allowsAutomaticUnlock(
            isiOSAppOnMac: true, isiOSAppOnVision: false
        ))
        XCTAssertFalse(BiometricAutoUnlockPolicy.allowsAutomaticUnlock(
            isiOSAppOnMac: false, isiOSAppOnVision: true
        ))
        XCTAssertTrue(BiometricAutoUnlockPolicy.allowsAutomaticUnlock(
            isiOSAppOnMac: false, isiOSAppOnVision: false
        ))
    }

    func testBiometricAutoUnlockPolicyMatchesPlatformInTestEnvironment() {
        XCTAssertTrue(BiometricAutoUnlockPolicy.allowsAutomaticUnlock)
    }

    /// A cancelled auto-unlock prompt used to leave the opening screen up
    /// for good (#268): the cycle's one attempt was spent, so nothing else
    /// would replace it with the unlock form.
    func testCancelledAutoUnlockPromptHandsTheScreenToTheUnlockForm() async throws {
        let vm = try makeViewModel(biometricCompositeKeyOperation: { _, _ in throw LAError(.userCancel) })

        XCTAssertTrue(vm.claimBiometricAutoUnlockAttempt())
        let outcome = await vm.unlockWithBiometrics()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(vm.state, .locked)
        XCTAssertTrue(vm.hasAttemptedBiometricAutoUnlockThisLockCycle)
        XCTAssertFalse(vm.isAwaitingBiometricAutoUnlock)
        XCTAssertFalse(vm.claimBiometricAutoUnlockAttempt(), "The cycle must not prompt a second time")
    }

    func testEachLockCycleGetsOneAutoUnlockAttempt() async throws {
        let vm = try makeViewModel()

        XCTAssertTrue(vm.claimBiometricAutoUnlockAttempt())
        vm.releaseBiometricAutoUnlockAttempt()
        XCTAssertFalse(vm.hasAttemptedBiometricAutoUnlockThisLockCycle, "An attempt that showed no prompt is given back")

        XCTAssertTrue(vm.claimBiometricAutoUnlockAttempt())
        vm.lock()
        XCTAssertFalse(vm.hasAttemptedBiometricAutoUnlockThisLockCycle, "A new lock cycle starts without an attempt")
        XCTAssertTrue(vm.claimBiometricAutoUnlockAttempt())
    }

    func testBiometricUnlockAvailabilityNeedsAStoredKeyThatIsNotDue() throws {
        let savedInterval = SettingsService.quickUnlockPasswordInterval
        defer { SettingsService.quickUnlockPasswordInterval = savedInterval }
        let reference = try makeReference()
        let matrix: [(stored: Bool, available: Bool, due: Bool, expected: DatabaseViewModel.BiometricUnlockAvailability)] = [
            (true, true, false, .available),
            (true, false, false, .unavailableWithStoredKey),
            (false, true, false, .none),
            (false, false, false, .none),
            (true, true, true, .none),
            (true, false, true, .none),
        ]
        for row in matrix {
            SettingsService.quickUnlockPasswordInterval = row.due ? .always : .never
            let vm = DatabaseViewModel(
                databaseReference: reference,
                storedKeyPresenceCheck: { _ in row.stored },
                quickUnlockAvailabilityCheck: { row.available }
            )

            XCTAssertEqual(vm.biometricUnlockAvailability, row.expected, "\(row)")
            XCTAssertEqual(vm.canUseBiometrics, row.expected == .available, "\(row)")
        }
    }

    /// The read returns a correct key's database after Cancel: it must
    /// neither unlock nor reach the KDF, and the cancel counts as a manual lock.
    func testCancellingAnOpenDropsItsLateSuccess() async throws {
        let url = try fixtureURL()
        let data = try Data(contentsOf: url)
        let gate = OpenGate()
        let vm = DatabaseViewModel(
            databaseReference: try makeReference(),
            localDatabaseReadOperation: { _ in
                await gate.hold()
                return DatabaseViewModel.LocalDatabaseReadResult(url: url, data: data)
            }
        )
        let unlock = Task { await vm.unlock(password: fixturePassword) }
        await gate.waitUntilHeld()
        XCTAssertState(vm.state, is: .unlocking)
        XCTAssertTrue(vm.canCancelUnlockAttempt)
        let cycle = vm.lockCycleID

        XCTAssertTrue(vm.cancelUnlockAttempt())

        XCTAssertState(vm.state, is: .locked)
        XCTAssertFalse(vm.canCancelUnlockAttempt)
        XCTAssertTrue(vm.didManuallyLock)
        XCTAssertEqual(vm.lockCycleID, cycle + 1)
        XCTAssertNil(vm.lastLockCause, "A session that never opened has no lock cause")
        await gate.release()
        let didUnlock = await unlock.value
        XCTAssertFalse(didUnlock, "A cancelled attempt does not report an unlock")
        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.rootGroup)
        XCTAssertNil(vm.compositeKey)
        XCTAssertNil(vm.sessionKey)
        XCTAssertNil(vm.openFailure)
        XCTAssertEqual(vm.failedAttempts, 0)
        XCTAssertEqual(vm.lockCycleID, cycle + 1)
    }

    func testCancelUnlockAttemptIsRefusedUnlessAnOpenIsRunning() async throws {
        let vm = try makeViewModel()

        XCTAssertFalse(vm.canCancelUnlockAttempt)
        XCTAssertFalse(vm.cancelUnlockAttempt())
        XCTAssertFalse(vm.didManuallyLock)
        XCTAssertEqual(vm.lockCycleID, 0)

        await vm.unlock(password: fixturePassword)
        XCTAssertFalse(vm.cancelUnlockAttempt())
        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertFalse(vm.didManuallyLock)

        await vm.unlock(password: "wrong")
        XCTAssertNotNil(vm.openFailure)
        XCTAssertFalse(vm.canCancelUnlockAttempt)
        XCTAssertFalse(vm.cancelUnlockAttempt())
        XCTAssertNotNil(vm.openFailure)
    }

    func testDismissOpenFailureReturnsToTheFormOnlyFromAFailure() async throws {
        let vm = try makeViewModel()
        let cycle = vm.lockCycleID

        vm.dismissOpenFailure()
        XCTAssertState(vm.state, is: .locked)

        await vm.unlock(password: "wrong")
        XCTAssertNotNil(vm.openFailure)
        vm.dismissOpenFailure()
        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.openFailure)
        XCTAssertEqual(vm.failedAttempts, 1, "Leaving the failure does not forgive the attempt")
        XCTAssertEqual(vm.lockCycleID, cycle)

        await vm.unlock(password: fixturePassword)
        vm.dismissOpenFailure()
        XCTAssertState(vm.state, is: .unlocked)
    }

    /// A biometric prompt answered after Cancel must not unlock either.
    func testCancellingDuringTheBiometricPromptDropsItsLateAnswer() async throws {
        let gate = OpenGate()
        let vm = try makeViewModel(
            biometricCompositeKeyOperation: { [fixturePassword] _, _ in
                await gate.hold()
                return QuickUnlockKeys(storedKey: try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil))
            }
        )
        let unlock = Task { await vm.unlockWithBiometrics() }
        await gate.waitUntilHeld()

        XCTAssertTrue(vm.cancelUnlockAttempt())
        await gate.release()
        let outcome = await unlock.value

        XCTAssertEqual(outcome, .failed)
        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.rootGroup)
        XCTAssertNil(vm.openFailure)
        XCTAssertTrue(vm.didManuallyLock)
    }

    func testUnlockWithCorrectPasswordTransitionsToUnlocked() async throws {
        let vm = try makeViewModel()

        let wrongAttemptUnlocked = await vm.unlock(password: "wrong")
        let didUnlock = await vm.unlock(password: fixturePassword)

        XCTAssertFalse(wrongAttemptUnlocked)
        XCTAssertTrue(didUnlock)
        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNotNil(vm.rootGroup)
        XCTAssertFalse(vm.rootGroup?.allEntries.isEmpty ?? true)
    }

    func testBiometricUnlockOpensDatabaseWithTheStoredCompositeKey() async throws {
        let vm = try makeViewModel(
            biometricCompositeKeyOperation: { [fixturePassword] _, _ in
                QuickUnlockKeys(
                    storedKey: try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil)
                )
            }
        )

        let outcome = await vm.unlockWithBiometrics()

        XCTAssertEqual(outcome, .unlocked)
        XCTAssertState(vm.state, is: .unlocked)
    }

    /// LocalAuthentication answers `notInteractive` when it cannot present its
    /// prompt because the app is not foreground-active — what lock-on-background
    /// and Quick Launch used to trigger (#60). Nothing was shown, so this is not
    /// an unlock failure: the database stays locked and re-armable rather than
    /// stranding the session on a "biometric.unexpected" error screen.
    func testBiometricUnlockStaysLockedWhenThePromptCannotBePresented() async throws {
        let vm = try makeViewModel(
            biometricCompositeKeyOperation: { _, _ in throw LAError(.notInteractive) }
        )

        let outcome = await vm.unlockWithBiometrics()

        XCTAssertEqual(outcome, .promptUnavailable)
        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.openFailure)
    }

    /// The prompt offers a "Use Password" fallback; taking it is a choice, not
    /// a failure.
    func testBiometricUnlockStaysLockedWhenTheUserChoosesThePasswordFallback() async throws {
        let vm = try makeViewModel(
            biometricCompositeKeyOperation: { _, _ in throw LAError(.userFallback) }
        )

        let outcome = await vm.unlockWithBiometrics()

        XCTAssertEqual(outcome, .passwordFallback)
        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.openFailure)
    }

    /// Dismissing the prompt, including an automatic one, is how a user
    /// says they will type the password instead.
    func testBiometricUnlockStaysLockedWhenThePromptIsDismissed() async throws {
        for code in [LAError.Code.userCancel, .systemCancel, .appCancel] {
            let vm = try makeViewModel(
                biometricCompositeKeyOperation: { _, _ in throw LAError(code) }
            )

            let outcome = await vm.unlockWithBiometrics()

            XCTAssertEqual(outcome, .cancelled, "\(code)")
            XCTAssertState(vm.state, is: .locked)
            XCTAssertNil(vm.openFailure, "\(code)")
        }
    }

    func testBiometricUnlockStillSurfacesRealBiometricFailures() async throws {
        let vm = try makeViewModel(
            biometricCompositeKeyOperation: { _, _ in throw LAError(.biometryLockout) }
        )

        let outcome = await vm.unlockWithBiometrics()

        XCTAssertEqual(outcome, .failed)
        let failure = try XCTUnwrap(vm.openFailure)
        XCTAssertEqual(failure.errorCode, "biometric.unavailable")
        XCTAssertEqual(failure.category, DatabaseOpenFailure.Category.biometric)
    }

    /// On the Mac the combined prompt can fail with the watch unavailable;
    /// like a biometric one, it must not count toward the lockout.
    func testQuickUnlockWithNoMechanismAvailableIsNotAFailedAttempt() async throws {
        let vm = try makeViewModel(
            biometricCompositeKeyOperation: { _, _ in throw LAError(.companionNotAvailable) }
        )

        let outcome = await vm.unlockWithBiometrics()

        XCTAssertEqual(outcome, .failed)
        let failure = try XCTUnwrap(vm.openFailure)
        XCTAssertEqual(failure.errorCode, "biometric.unavailable")
        XCTAssertEqual(failure.category, DatabaseOpenFailure.Category.biometric)
        XCTAssertEqual(vm.failedAttempts, 0)
    }

    /// Authentication succeeded but the item could not be read, e.g. after
    /// the enrolled fingerprints changed: point at the master password, which
    /// writes a fresh item, instead of the generic "couldn't open" screen.
    func testUnreadableStoredKeyAsksForTheMasterPassword() async throws {
        let vm = try makeViewModel(
            biometricCompositeKeyOperation: { _, _ in
                throw KeychainService.KeychainError.retrieveFailed(errSecInteractionNotAllowed)
            }
        )

        let outcome = await vm.unlockWithBiometrics()

        XCTAssertEqual(outcome, .failed)
        let failure = try XCTUnwrap(vm.openFailure)
        XCTAssertEqual(failure.errorCode, "biometric.stored_key_unavailable")
        XCTAssertEqual(failure.category, DatabaseOpenFailure.Category.biometric)
        XCTAssertTrue(failure.summary.contains("master password"))
        XCTAssertTrue(failure.canRetryUnlock)
        XCTAssertFalse(failure.canRetryQuickUnlock)
        XCTAssertFalse(failure.canChooseDifferentFile)
        XCTAssertEqual(vm.failedAttempts, 0)
    }

    /// Every biometric failure leaves password unlock available, so the
    /// failure screen must keep the password form up.
    func testBiometricFailuresKeepThePasswordFormAvailable() {
        let errors: [Error] = [
            LAError(.userCancel),
            LAError(.authenticationFailed),
            LAError(.biometryLockout),
            LAError(.companionNotAvailable),
            LAError(.invalidContext),
            KeychainService.KeychainError.retrieveFailed(errSecAuthFailed),
        ]

        for error in errors {
            let failure = DatabaseOpenFailure.classify(error, isCloudBacked: false)
            XCTAssertEqual(failure.category, .biometric, "\(error)")
            XCTAssertTrue(failure.canRetryUnlock, failure.errorCode)
        }
    }

    func testOnlyAnUnreadableStoredKeyStopsRetryingQuickUnlock() {
        let transient = DatabaseOpenFailure.classify(LAError(.authenticationFailed), isCloudBacked: false)
        let unreadable = DatabaseOpenFailure.classify(
            KeychainService.KeychainError.retrieveFailed(errSecAuthFailed),
            isCloudBacked: false
        )

        XCTAssertTrue(transient.canRetryQuickUnlock)
        XCTAssertFalse(unreadable.canRetryQuickUnlock)
    }

    func testUnlockCloudDatabaseDoesNotRewriteSharedCache() async throws {
        // A cloud unlock reads its bytes FROM the shared cache, so rewriting
        // them used to silently revert an AutoFill save that landed in the
        // meantime. The cache here holds fresher bytes and must survive the
        // unlock untouched.
        let reference = makeCloudReference(remoteRev: "rev-1")
        let fixtureData = try Data(contentsOf: fixtureURL())
        let pendingAutoFillBytes = Data("pending-autofill-save-bytes".utf8)
        try DatabaseListStore.cacheDatabaseCopy(pendingAutoFillBytes, for: reference)

        let vm = try makeViewModel(
            reference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: fixtureData,
                    status: .current
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        guard case .unlocked = vm.state else {
            return XCTFail("Expected a successful cloud unlock before checking the cache")
        }

        let cacheBytes = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        XCTAssertEqual(cacheBytes, pendingAutoFillBytes)
    }

    func testCreatedDatabaseInitializerStartsUnlocked() async throws {
        let created = try await DatabaseCreationService.create(
            request: DatabaseCreationRequest(
                displayName: "Created",
                destination: .appOnlyAcknowledged,
                password: "created password"
            )
        )

        let vm = DatabaseViewModel(createdDatabase: created)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.databaseReference.id, created.reference.id)
        XCTAssertEqual(vm.openTimeSHA512, created.openTimeSHA512)
        XCTAssertEqual(vm.visibleRootGroup?.name, "Created")
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, created.reference.id)
    }

    func testCreatedDatabaseCanSaveFirstEntry() async throws {
        let created = try await DatabaseCreationService.create(
            request: DatabaseCreationRequest(
                displayName: "First Entry",
                destination: .appOnlyAcknowledged,
                password: "created save password"
            )
        )
        let vm = DatabaseViewModel(createdDatabase: created)
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        let initialContentRevision = vm.contentRevision

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(
                    title: "First Saved Entry",
                    username: "alice",
                    password: "saved-secret",
                    url: "https://example.com"
                )
            )
        )
        XCTAssertGreaterThan(vm.contentRevision, initialContentRevision)
        XCTAssertEqual(vm.group(withID: parentGroupID)?.entries.map(\.title), ["First Saved Entry"])

        try await vm.save()

        let cachedURL = try XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: created.reference))
        let parsed = try KDBXParser.parse(
            data: Data(contentsOf: cachedURL),
            password: "created save password",
            sessionKey: SymmetricKey(size: .bits256)
        )
        XCTAssertTrue(parsed.allEntries.contains(where: { $0.title == "First Saved Entry" }))
        XCTAssertNil(vm.draft)
        XCTAssertFalse(vm.isDirty)
    }

    /// End-to-end proof for #14: hide a group, save through the real save path,
    /// then read the encrypted file back from disk and check that AutoFill's
    /// actual entry source no longer offers the entry.
    func testHiddenGroupSurvivesSaveAndStaysOutOfCredentialStore() async throws {
        let password = "hidden group save password"
        let created = try await DatabaseCreationService.create(
            request: DatabaseCreationRequest(
                displayName: "Hidden Group Persistence",
                destination: .appOnlyAcknowledged,
                password: password
            )
        )
        let vm = DatabaseViewModel(createdDatabase: created)
        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.createGroup(named: "Banking", in: rootGroupID)
        let hiddenGroupID = try XCTUnwrap(
            vm.group(withID: rootGroupID)?.groups.first(where: { $0.name == "Banking" })?.id
        )
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: hiddenGroupID,
                draft: EntryDraftPayload(
                    title: "Bank Login",
                    username: "alice",
                    password: "bank-secret",
                    url: "https://bank.example.com"
                )
            )
        )
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: rootGroupID,
                draft: EntryDraftPayload(
                    title: "Mail Login",
                    username: "alice",
                    password: "mail-secret",
                    url: "https://mail.example.com"
                )
            )
        )

        try vm.setGroupExcludedFromAutoFill(true, groupID: hiddenGroupID)
        try await vm.save()

        let cachedURL = try XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: created.reference))
        let reparsedRoot = try KDBXParser.parse(
            data: Data(contentsOf: cachedURL),
            password: password,
            sessionKey: SymmetricKey(size: .bits256)
        )

        let reparsedHiddenGroup = try XCTUnwrap(
            Self.findGroup(withID: hiddenGroupID, in: reparsedRoot)
        )
        XCTAssertEqual(
            reparsedHiddenGroup.searchingEnabled,
            .disabled,
            "The flag must survive a real encrypted save and reload"
        )

        let offeredTitles = Set(
            DatabaseViewModel.credentialStoreEntries(from: reparsedRoot).map(\.title)
        )
        XCTAssertTrue(
            offeredTitles.contains("Mail Login"),
            "Entries outside the hidden group must still be offered"
        )
        XCTAssertFalse(
            offeredTitles.contains("Bank Login"),
            "The hidden group's entry must not reach AutoFill after a save and reload"
        )
    }

    private static func findGroup(withID groupID: UUID, in group: KPGroup) -> KPGroup? {
        if group.id == groupID { return group }
        for childGroup in group.groups {
            if let match = findGroup(withID: groupID, in: childGroup) { return match }
        }
        return nil
    }

    func testSetNicknamePersistsAndRefreshesCurrentReference() throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)

        vm.setNickname("Travel Vault")

        let storedReference = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        XCTAssertEqual(storedReference.nickname, "Travel Vault")
        XCTAssertEqual(vm.databaseReference.nickname, "Travel Vault")
        XCTAssertEqual(vm.databaseDisplayName, "Travel Vault")
    }

    func testUnlockLegacyKDBX31ForcesReadOnlyMode() async throws {
        let reference = try TestDatabaseSupport.makeReference(for: legacyFixtureURL())
        let vm = try makeViewModel(reference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.openedFormatVersion, .kdbx3_1)
        XCTAssertTrue(vm.isFormatReadOnly)
        XCTAssertTrue(vm.isReadOnly)
    }

    func testUnlockCachesPerDatabaseCopy() async throws {
        let reference = try makeReference()
        let vm = DatabaseViewModel(databaseReference: reference)
        let sourceURL = try fixtureURL()

        await vm.unlock(password: fixturePassword)

        let cachedURL = try XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: reference.id))
        XCTAssertEqual(cachedURL.lastPathComponent, "\(reference.id.uuidString).kdbx")
        XCTAssertEqual(try Data(contentsOf: cachedURL), try Data(contentsOf: sourceURL))
    }

    /// The cache refresh runs alongside the KDF and parse, but every attempt
    /// joins it: a failed attempt has refreshed a stale cache by the time it
    /// reports, read keys publish only after it, and an unchanged cache is
    /// left unwritten.
    func testUnlockJoinsTheSharedCacheRefreshAndLeavesAnUnchangedCacheUnwritten() async throws {
        let reference = try makeReference()
        let source = try Data(contentsOf: fixtureURL())
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let cacheAtKeyPublication = OSAllocatedUnfairLock<[Data?]>(initialState: [])
        let vm = DatabaseViewModel(databaseReference: reference, localReadKeyPersistOperation: { _, _, _ in
            cacheAtKeyPublication.withLock { $0.append(try? Data(contentsOf: cacheURL)) }
            return true
        })
        var stale = source
        stale[stale.count - 1] ^= 0xFF
        try writeAtomicallyAndDurably(stale, to: cacheURL, directoryAnchor: AppGroupContainer.url)

        await vm.unlock(password: "wrong password")
        XCTAssertState(vm.state, is: .error)
        XCTAssertEqual(try Data(contentsOf: cacheURL), source)

        try writeAtomicallyAndDurably(stale, to: cacheURL, directoryAnchor: AppGroupContainer.url)
        await vm.unlock(password: fixturePassword)
        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(cacheAtKeyPublication.withLock { $0 }, [source])

        let inode = { try FileManager.default.attributesOfItem(atPath: cacheURL.path)[.systemFileNumber] as? NSNumber }
        let refreshed = try inode()
        vm.lock()
        await vm.unlock(password: fixturePassword)
        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(try inode(), refreshed, "An unchanged cache is not rewritten")
        XCTAssertEqual(try Data(contentsOf: cacheURL), source)
    }

    func testUnlockCapturesOpenTimeSHA512() async throws {
        let vm = try makeViewModel()
        let expectedHash = FileDigest.sha512(try Data(contentsOf: fixtureURL()))

        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.openTimeSHA512, expectedHash)
    }

    func testUnlockRecordsTheSessionHeaderAndLockForgetsIt() async throws {
        let vm = try makeViewModel()
        let databaseID = vm.databaseReference.id
        defer { LocalDatabaseSaver.SessionHeaderStore.forget(databaseID: databaseID) }

        await vm.unlock(password: fixturePassword)
        let openedSHA512 = try XCTUnwrap(vm.openTimeSHA512)
        XCTAssertNotNil(LocalDatabaseSaver.SessionHeaderStore.fields(databaseID: databaseID, fileSHA512: openedSHA512))

        vm.lock()
        XCTAssertNil(LocalDatabaseSaver.SessionHeaderStore.fields(databaseID: databaseID, fileSHA512: openedSHA512))

        // A save that finishes after the lock records the version it wrote
        // through `advance`, which must not re-create the forgotten entry.
        let written = Data(repeating: 0xC3, count: 64)
        LocalDatabaseSaver.Environment.live.recordSessionHeader(.init(streamID: 3, unknownFields: []), written, databaseID)
        XCTAssertNil(LocalDatabaseSaver.SessionHeaderStore.fields(databaseID: databaseID, fileSHA512: written))
    }

    func testAttachmentDataReturnsNilBeforeUnlockAndForDanglingRefAfterUnlock() async throws {
        let vm = try makeViewModel()

        let beforeUnlock = await vm.attachmentData(for: KPAttachment(name: "missing.txt", ref: 0))
        XCTAssertNil(beforeUnlock)

        await vm.unlock(password: fixturePassword)

        let danglingRef = await vm.attachmentData(for: KPAttachment(name: "missing.txt", ref: 0))
        XCTAssertNil(danglingRef)

        vm.lock()
        let afterLock = await vm.attachmentData(for: KPAttachment(name: "missing.txt", ref: 0))
        XCTAssertNil(afterLock)
    }

    func testUnlockFailsWhenLocalBookmarkCannotBeResolved() async throws {
        var reference = try makeReference()
        reference.bookmarkData = Data("invalid-bookmark".utf8)
        DatabaseListStore.testUpsert(reference)

        try writeAtomicallyAndDurably(Data(contentsOf: fixtureURL()), to: DatabaseListStore.cacheLocation(for: reference), directoryAnchor: AppGroupContainer.url)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertState(vm.state, is: .error)
        XCTAssertNil(vm.rootGroup)
        // The removal affordance is scoped to Documents-resident references.
        XCTAssertFalse(vm.canRemoveMissingDocumentsFile)
    }

    func testMissingDocumentsFileUnlockOffersRemoveFromList() async throws {
        let documentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        DatabaseListStore.documentsDirectoryOverride = documentsDirectory
        defer {
            DatabaseListStore.documentsDirectoryOverride = nil
            try? FileManager.default.removeItem(at: documentsDirectory)
        }

        let fileURL = documentsDirectory.appendingPathComponent("resident.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: fileURL)
        let reference = try DatabaseListStore.add(url: fileURL)
        try FileManager.default.removeItem(at: fileURL)

        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.openFailure?.errorCode, "file.not_found")
        XCTAssertTrue(vm.canRemoveMissingDocumentsFile)

        // Same consequences as a manual list removal.
        await vm.removeMissingDocumentsDatabase()
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
        XCTAssertNil(DatabaseListStore.cachedDatabaseURL(for: reference.id))
    }

    func testRemoveMissingDocumentsFileIsNoOpOnceFileIsRestored() async throws {
        let documentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        DatabaseListStore.documentsDirectoryOverride = documentsDirectory
        defer {
            DatabaseListStore.documentsDirectoryOverride = nil
            try? FileManager.default.removeItem(at: documentsDirectory)
        }

        let fileURL = documentsDirectory.appendingPathComponent("resident.kdbx")
        let fixtureData = try Data(contentsOf: fixtureURL())
        try fixtureData.write(to: fileURL)
        let reference = try DatabaseListStore.add(url: fileURL)
        try FileManager.default.removeItem(at: fileURL)

        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        XCTAssertTrue(vm.canRemoveMissingDocumentsFile)

        // The affordance is evaluated once when the failure is recorded, so
        // it stays visible — but a remove after the file came back must be a
        // no-op (re-verified at action time) and clear the stale flag.
        try fixtureData.write(to: fileURL)
        await vm.removeMissingDocumentsDatabase()
        XCTAssertEqual(DatabaseListStore.databases.map(\.id), [reference.id])
        XCTAssertFalse(vm.canRemoveMissingDocumentsFile)
    }

    func testRetryUnlockSucceedsAfterScannerHealsStoredReference() async throws {
        let documentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        DatabaseListStore.documentsDirectoryOverride = documentsDirectory
        defer {
            DatabaseListStore.documentsDirectoryOverride = nil
            try? FileManager.default.removeItem(at: documentsDirectory)
        }

        let fileURL = documentsDirectory.appendingPathComponent("resident.kdbx")
        let fixtureData = try Data(contentsOf: fixtureURL())
        try fixtureData.write(to: fileURL)
        let reference = try DatabaseListStore.add(url: fileURL)
        try FileManager.default.removeItem(at: fileURL)

        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.openFailure?.errorCode, "file.not_found")

        // Restore the file (delete+recopy, so the original bookmark is dead)
        // and let the foreground scan heal the stored reference. The unlock
        // sheet is still open on its pre-heal reference snapshot; Try Again
        // must pick up the healed bookmark instead of failing again.
        try fixtureData.write(to: fileURL)
        DocumentsVaultScanner.scan(directory: documentsDirectory)

        await vm.unlock(password: fixturePassword)
        XCTAssertState(vm.state, is: .unlocked)
    }

    func testRetryUnlockAdoptsRederivedIdentityFromStoredReference() async throws {
        let documentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        DatabaseListStore.documentsDirectoryOverride = documentsDirectory
        defer {
            DatabaseListStore.documentsDirectoryOverride = nil
            try? FileManager.default.removeItem(at: documentsDirectory)
        }

        let fileURL = documentsDirectory.appendingPathComponent("resident.kdbx")
        let fixtureData = try Data(contentsOf: fixtureURL())
        try fixtureData.write(to: fileURL)
        let reference = try DatabaseListStore.add(url: fileURL)
        let vm = DatabaseViewModel(databaseReference: reference)

        // Files-app rename, noticed by a foreground scan: the stored
        // reference's filename follows the file, the sheet's snapshot keeps
        // the old one.
        let renamedURL = documentsDirectory.appendingPathComponent("renamed.kdbx")
        try FileManager.default.moveItem(at: fileURL, to: renamedURL)
        DocumentsVaultScanner.scan(directory: documentsDirectory)

        // Finder replace over USB (delete+recopy) kills the snapshot's
        // bookmark; the next scan heals the stored reference at its rederived
        // path. The snapshot can no longer self-heal — its path-keyed rebind
        // looks at the old filename.
        try FileManager.default.removeItem(at: renamedURL)
        try fixtureData.write(to: renamedURL)
        DocumentsVaultScanner.scan(directory: documentsDirectory)

        XCTAssertEqual(DatabaseListStore.databases.map(\.id), [reference.id])

        await vm.unlock(password: fixturePassword)
        XCTAssertState(vm.state, is: .unlocked)
    }

    func testUnlockShowsServerUnavailableWhenLocalReadTimesOut() async throws {
        let reference = try makeReference()
        let vm = DatabaseViewModel(
            databaseReference: reference,
            localDatabaseReadOperation: { _ in
                throw CoordinatedFileReader.TimeoutError.timedOut
            }
        )

        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.openFailure?.errorCode, "file.read_timeout")
        XCTAssertEqual(vm.openFailure?.category, .fileAccess)
        XCTAssertFalse(vm.openFailure?.countsTowardFailedAttempts ?? true)
    }

    func testUnlockFailsWhenDatabaseFileIsInTrash() async throws {
        // A bookmark can follow a deleted file into the trash, so unlock must
        // refuse the stale copy instead of silently opening it.
        let fileManager = FileManager.default
        let trashDirectoryURL = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(".Trash", isDirectory: true)
        try fileManager.createDirectory(at: trashDirectoryURL, withIntermediateDirectories: true)
        let trashedURL = trashDirectoryURL.appendingPathComponent("test.kdbx")
        try fileManager.copyItem(at: fixtureURL(), to: trashedURL)
        let reference = try TestDatabaseSupport.makeReference(for: trashedURL)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertState(vm.state, is: .error)
        XCTAssertEqual(vm.openFailure?.errorCode, "file.in_recently_deleted")
        XCTAssertEqual(vm.openFailure?.category, .fileAccess)
        XCTAssertFalse(vm.openFailure?.countsTowardFailedAttempts ?? true)
        XCTAssertNil(vm.rootGroup)
        XCTAssertNil(DatabaseListStore.cachedDatabaseURL(for: reference.id))
    }

    func testTrashRecoveryGuidanceMatchesPlatform() throws {
        let error = DatabaseListStore.LocalDatabaseFileError.databaseInTrash
        let failure = DatabaseOpenFailure.classify(error, isCloudBacked: false)
        let description = try XCTUnwrap(error.errorDescription)

        #if os(macOS)
        XCTAssertEqual(failure.title, String(localized: "Database Is in the Trash"))
        XCTAssertTrue(failure.summary.contains("Finder"))
        XCTAssertTrue(description.contains("Finder"))
        XCTAssertFalse(failure.summary.contains("Files app"))
        XCTAssertFalse(description.contains("Files app"))
        #else
        XCTAssertEqual(failure.title, String(localized: "Database Is in Recently Deleted"))
        XCTAssertEqual(failure.summary, String(localized: "The database file was moved to Recently Deleted in the Files app — it may have been deleted, or replaced by a newer copy. Restore it in Files, or choose the current file with Locate Database File."))
        XCTAssertEqual(description, String(localized: "The database file is in Recently Deleted in the Files app. Restore it in Files, or choose the current file with Locate Database File in KeeForge."))
        #endif
    }

    func testRelinkAfterProviderReplacedFileUnlocksSameReference() async throws {
        // #53: a File Provider replaced the synced item, so the saved bookmark
        // no longer resolves and unlock fails with file.not_found. Relinking
        // to the current file must recover the same reference — no remove and
        // re-add, which would drop the cached copy, backups, and saved key.
        let fixtureData = try Data(contentsOf: fixtureURL())
        var reference = try TestDatabaseSupport.makeReference(for: fixtureURL(), nickname: "Synced")
        reference.bookmarkData = Data("unresolvable-bookmark".utf8)
        DatabaseListStore.testUpsert(reference)
        try writeAtomicallyAndDurably(fixtureData, to: DatabaseListStore.cacheLocation(for: reference), directoryAnchor: AppGroupContainer.url)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.openFailure?.errorCode, "file.not_found")
        XCTAssertTrue(vm.canRelinkDatabaseFile)
        XCTAssertNotNil(DatabaseListStore.cachedDatabaseURL(for: reference.id))

        let currentURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("test.kdbx")
        try FileManager.default.createDirectory(
            at: currentURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fixtureData.write(to: currentURL)

        try vm.relinkDatabaseFile(to: currentURL)

        XCTAssertState(vm.state, is: .locked)
        XCTAssertFalse(vm.canRelinkDatabaseFile)
        XCTAssertEqual(vm.databaseReference.id, reference.id)
        XCTAssertEqual(vm.databaseReference.nickname, "Synced")
        XCTAssertEqual(DatabaseListStore.databases.map(\.id), [reference.id])

        await vm.unlock(password: fixturePassword)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqualFilePaths(DatabaseListStore.resolveDatabaseURL(for: vm.databaseReference), currentURL)
    }

    func testRelinkStaysOfferedAfterAWrongPickUntilAnUnlockSucceeds() async throws {
        // Picking another valid KDBX fails as a wrong password, which alone
        // never offers a relink; the unproven relink must keep it offered,
        // across a fresh view model too, until the right file unlocks.
        let fixtureData = try Data(contentsOf: fixtureURL())
        var reference = try TestDatabaseSupport.makeReference(for: fixtureURL())
        reference.bookmarkData = Data("unresolvable-bookmark".utf8)
        DatabaseListStore.testUpsert(reference)
        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.openFailure?.errorCode, "file.not_found")

        let wrongURL = try makeRelinkTarget(
            copying: TestDatabaseSupport.fixtureURL(named: "demo", bundle: Bundle(for: DatabaseViewModelTests.self))
        )
        try vm.relinkDatabaseFile(to: wrongURL)
        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.openFailure?.errorCode, "auth.invalid_credentials")
        XCTAssertTrue(vm.canRelinkDatabaseFile)

        let reopened = DatabaseViewModel(databaseReference: try XCTUnwrap(DatabaseListStore.databases.first))
        await reopened.unlock(password: fixturePassword)

        XCTAssertEqual(reopened.openFailure?.errorCode, "auth.invalid_credentials")
        XCTAssertTrue(reopened.canRelinkDatabaseFile)

        let currentURL = try makeRelinkTarget(copying: fixtureURL())
        XCTAssertEqual(try Data(contentsOf: currentURL), fixtureData)
        try reopened.relinkDatabaseFile(to: currentURL)
        await reopened.unlock(password: fixturePassword)

        XCTAssertState(reopened.state, is: .unlocked)
        XCTAssertEqual(DatabaseListStore.databases.first?.hasUnverifiedRelink, false)

        reopened.lock()
        await reopened.unlock(password: "wrong password")

        XCTAssertEqual(reopened.openFailure?.errorCode, "auth.invalid_credentials")
        XCTAssertFalse(reopened.canRelinkDatabaseFile)
    }

    private func makeRelinkTarget(copying sourceURL: URL) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(sourceURL.lastPathComponent)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sourceURL, to: url)
        return url
    }

    func testRelinkIsOfferedForRecentlyDeletedButNotForServerTimeouts() async throws {
        let fileManager = FileManager.default
        let trashDirectoryURL = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(".Trash", isDirectory: true)
        try fileManager.createDirectory(at: trashDirectoryURL, withIntermediateDirectories: true)
        let trashedURL = trashDirectoryURL.appendingPathComponent("test.kdbx")
        try fileManager.copyItem(at: fixtureURL(), to: trashedURL)
        let trashedReference = try TestDatabaseSupport.makeReference(for: trashedURL)
        let trashedVM = DatabaseViewModel(databaseReference: trashedReference)

        await trashedVM.unlock(password: fixturePassword)

        XCTAssertEqual(trashedVM.openFailure?.errorCode, "file.in_recently_deleted")
        XCTAssertTrue(trashedVM.canRelinkDatabaseFile)

        let timeoutVM = DatabaseViewModel(
            databaseReference: try makeReference(),
            localDatabaseReadOperation: { _ in
                throw CoordinatedFileReader.TimeoutError.timedOut
            }
        )

        await timeoutVM.unlock(password: fixturePassword)

        XCTAssertEqual(timeoutVM.openFailure?.errorCode, "file.read_timeout")
        XCTAssertFalse(timeoutVM.canRelinkDatabaseFile)
    }

    func testRelinkIsNotOfferedForWrongPassword() async throws {
        let vm = try makeViewModel()

        await vm.unlock(password: "wrong password")

        XCTAssertEqual(vm.openFailure?.category, .authentication)
        XCTAssertFalse(vm.canRelinkDatabaseFile)
    }

    func testBlockingFileAccessTimesOutWithoutBlockingCallerActor() async {
        do {
            let _: Data = try await CoordinatedFileReader.performBlocking(timeout: .milliseconds(20)) {
                Thread.sleep(forTimeInterval: 0.25)
                return Data("eventual result".utf8)
            }
            XCTFail("Expected the blocking file access to time out")
        } catch {
            XCTAssertEqual(error as? CoordinatedFileReader.TimeoutError, .timedOut)
        }
    }

    func testForegroundRefreshRepopulatesCredentialStoreWhenUnlocked() async throws {
        let vm = try makeViewModel()
        let expectedDatabaseID = vm.databaseReference.id

        let refreshExpectation = expectation(description: "Credential store repopulated after refresh")
        var populateCallCount = 0
        var observedDatabaseIDs: [UUID] = []
        CredentialIdentityStoreManager.populateObserver = { databaseID, _ in
            observedDatabaseIDs.append(databaseID)
            populateCallCount += 1
            if populateCallCount == 2 {
                refreshExpectation.fulfill()
            }
        }

        await vm.unlock(password: fixturePassword)
        vm.refreshSharedDatabaseCacheIfPossible()

        await fulfillment(of: [refreshExpectation], timeout: 30)
        XCTAssertEqual(populateCallCount, 2)
        XCTAssertEqual(
            observedDatabaseIDs,
            [expectedDatabaseID, expectedDatabaseID],
            "Every populate must be tagged with the unlocked database's id"
        )
    }

    func testApplyEntryEditRefreshesCredentialStoreFromDraft() async throws {
        let vm = try makeViewModel()
        let refreshExpectation = expectation(description: "Credential store refreshed after edit")
        var observedEntries: [[KPEntry]] = []

        CredentialIdentityStoreManager.populateObserver = { _, entries in
            observedEntries.append(entries)
            if observedEntries.count == 2 {
                refreshExpectation.fulfill()
            }
        }

        await vm.unlock(password: fixturePassword)

        let originalEntry = try XCTUnwrap(
            vm.rootGroup?.allEntries.first(where: {
                $0.hasPassword &&
                !$0.url.isEmpty &&
                !$0.username.isEmpty &&
                $0.totpConfig == nil &&
                $0.passkeyCredential == nil
            })
        )

        try vm.applyEntryEdit(
            .updateEntry(
                entryID: originalEntry.id,
                draft: EntryDraftPayload(
                    title: originalEntry.title,
                    username: "cache-updated-user",
                    password: "cache-updated-password",
                    url: "https://cache-update.example.com/login",
                    notes: originalEntry.notes,
                    customFields: originalEntry.customFields,
                    tags: originalEntry.tags
                )
            )
        )

        await fulfillment(of: [refreshExpectation], timeout: 30)

        let refreshedEntry = try XCTUnwrap(observedEntries.last?.first(where: { $0.id == originalEntry.id }))
        XCTAssertEqual(refreshedEntry.username, "cache-updated-user")
        XCTAssertEqual(refreshedEntry.url, "https://cache-update.example.com/login")
    }

    func testCreateGroupAddsSubgroupToParent() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let parentGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))

        try vm.createGroup(named: "Projects", in: parentGroup.id)

        let updatedParentGroup = try XCTUnwrap(vm.group(withID: parentGroup.id))
        XCTAssertTrue(updatedParentGroup.groups.contains(where: { $0.name == "Projects" }))
        XCTAssertTrue(vm.isDirty)
    }

    func testCreateGroupDuplicateNameThrowsTypedError() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let parentGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        try vm.createGroup(named: "Projects", in: parentGroup.id)

        XCTAssertThrowsError(
            try vm.createGroup(named: "projects", in: parentGroup.id)
        ) { error in
            XCTAssertEqual(
                error as? DatabaseDraft.DraftError,
                .duplicateGroupName(parentGroupID: parentGroup.id, name: "projects")
            )
        }
    }

    func testRecycleBinRestoreLegacyItemsChooseDestinationAndForeignReferencesResolve() async throws {
        let active = KPGroup(name: "Active")
        let legacy = KPEntry(title: "Legacy")
        var foreign = KPEntry(title: "Foreign")
        foreign.unknownXML = OpaqueXMLNodes(nodes: [.init(insertionIndex: 0,
            xml: "<PreviousParentGroup>\(active.id.kdbxBase64String)</PreviousParentGroup>")])
        let bin = KPGroup(name: "Recycle Bin", entries: [legacy, foreign])
        let root = KPGroup(name: "Root", groups: [KPGroup(name: "Visible", groups: [active, bin])], recycleBinUUID: bin.id)
        let vm = try await makeInjectedViewModel(rootGroup: root)
        XCTAssertNil(vm.originalRestoreDestination(for: .entry(legacy.id)))
        XCTAssertEqual(vm.originalRestoreDestination(for: .entry(foreign.id)), active.id)
        let revision = vm.contentRevision
        XCTAssertTrue(vm.restoreDestinationOptions(for: .entry(legacy.id)).contains { $0.id == active.id })
        XCTAssertEqual(vm.contentRevision, revision)
        XCTAssertFalse(vm.isDirty)
        try vm.restore(.entry(legacy.id), toGroupID: active.id)
        XCTAssertTrue(vm.group(withID: active.id)?.entries.contains { $0.id == legacy.id } == true)
    }

    func testRecycleBinRestoreConflictKeepsRecoveryStagedForResolution() async throws {
        let remoteData = Data("remote".utf8)
        let hash = FileDigest.sha512(remoteData)
        let vm = try makeViewModel(localSaveOperation: { _, _, _, _, _, _, _ in
            .conflict(remoteSHA512: hash, remoteData: remoteData)
        })
        await vm.unlock(password: fixturePassword)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        let entry = try XCTUnwrap(parent.entries.first)
        try vm.deleteEntry(entry.id, sendToRecycleBin: true)
        try vm.restore(.entry(entry.id), toGroupID: parent.id)
        await vm.saveHandlingError()
        XCTAssertNotNil(vm.saveConflict)
        XCTAssertTrue(vm.isDirty)
        XCTAssertEqual(vm.draft?.pendingEdits.count, 2)
        XCTAssertTrue(vm.group(withID: parent.id)?.entries.contains { $0.id == entry.id } == true)
        XCTAssertFalse(vm.canRestore(.entry(entry.id)))
        XCTAssertThrowsError(try vm.restore(.entry(entry.id), toGroupID: parent.id))
        XCTAssertNotNil(vm.saveConflict)
    }

    func testRecycleBinRestoreEntryRemembersParentAcrossSaveAndReopen() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        let entry = try XCTUnwrap(parent.entries.first)
        try vm.deleteEntry(entry.id, sendToRecycleBin: true)
        try await vm.save()
        vm.lock()
        await vm.unlock(password: fixturePassword)

        let item = DatabaseViewModel.RecycleBinItem.entry(entry.id)
        XCTAssertEqual(vm.originalRestoreDestination(for: item), parent.id)
        try vm.restore(item, toGroupID: parent.id)
        XCTAssertFalse(vm.isEntryInRecycleBin(entryID: entry.id))
        XCTAssertEqual(vm.folderPath(forEntryID: entry.id), "Work")
        vm.searchText = entry.title
        XCTAssertTrue(vm.searchResults.contains { $0.id == entry.id })
        try await vm.save()
        XCTAssertFalse(vm.isDirty)
        vm.lock()
        await vm.unlock(password: fixturePassword)
        XCTAssertTrue(vm.group(withID: parent.id)?.entries.contains { $0.id == entry.id } == true)
        XCTAssertEqual(vm.entry(withID: entry.id)?.username, entry.username)
    }

    func testRecycleBinOriginNamesTheFormerGroupAndDeletionTimeOfDirectItemsOnly() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let work = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        let entry = try XCTUnwrap(work.entries.first)
        let social = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Social" })
        let nestedEntry = try XCTUnwrap(social.entries.first)
        XCTAssertNil(vm.recycleBinOrigin(for: .entry(entry.id)), "A live entry has no recycle-bin origin")

        let beforeDeletion = Date()
        try vm.deleteEntry(entry.id, sendToRecycleBin: true)
        try vm.deleteGroup(social.id, sendToRecycleBin: true)

        let entryOrigin = try XCTUnwrap(vm.recycleBinOrigin(for: .entry(entry.id)))
        XCTAssertEqual(entryOrigin.groupName, "Work")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(entryOrigin.deletedAt), beforeDeletion.addingTimeInterval(-1))
        let groupOrigin = try XCTUnwrap(vm.recycleBinOrigin(for: .group(social.id)))
        XCTAssertEqual(groupOrigin.groupName, vm.databaseDisplayName, "The database root is named after the database")
        XCTAssertNil(
            vm.recycleBinOrigin(for: .entry(nestedEntry.id)),
            "Inside a recycled group LocationChanged dates the last move, not the deletion"
        )

        try vm.deleteGroup(work.id, sendToRecycleBin: true)
        let orphanedOrigin = try XCTUnwrap(vm.recycleBinOrigin(for: .entry(entry.id)))
        XCTAssertNil(orphanedOrigin.groupName, "A former group that is itself recycled is not named")
        XCTAssertNotNil(orphanedOrigin.deletedAt)
    }

    func testRecycleBinOriginIsWithheldForItemsRecycledWithoutAPreviousParent() async throws {
        let active = KPGroup(name: "Active")
        var legacy = KPEntry(title: "Legacy")
        legacy.locationChanged = Date(timeIntervalSinceReferenceDate: 0)
        var stamped = KPEntry(title: "Stamped")
        stamped.locationChanged = Date(timeIntervalSinceReferenceDate: 800_000_000)
        stamped.unknownXML = OpaqueXMLNodes(nodes: [.init(insertionIndex: 0,
            xml: "<PreviousParentGroup>\(active.id.kdbxBase64String)</PreviousParentGroup>")])
        let bin = KPGroup(name: "Recycle Bin", entries: [legacy, stamped])
        let root = KPGroup(name: "Root", groups: [KPGroup(name: "Visible", groups: [active, bin])], recycleBinUUID: bin.id)
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertNil(
            vm.recycleBinOrigin(for: .entry(legacy.id)),
            "Without PreviousParentGroup, LocationChanged may date an older move, not the deletion"
        )
        XCTAssertEqual(
            vm.recycleBinOrigin(for: .entry(stamped.id)),
            RecycleBinOrigin(groupName: "Active", deletedAt: stamped.locationChanged)
        )
    }

    func testRecycleBinOriginSummaryJoinsGroupAndRelativeDate() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let locale = Locale(identifier: "en_US")
        let from = String(localized: "From \("Work")")
        XCTAssertEqual(
            RecycleBinOrigin(groupName: "Work", deletedAt: now.addingTimeInterval(-86_400)).summary(relativeTo: now, locale: locale),
            from + " · " + String(localized: "Deleted \("yesterday")")
        )
        XCTAssertEqual(RecycleBinOrigin(groupName: "Work", deletedAt: nil).summary(relativeTo: now, locale: locale), from)
        XCTAssertEqual(
            RecycleBinOrigin(groupName: nil, deletedAt: now.addingTimeInterval(60)).summary(relativeTo: now, locale: locale),
            String(localized: "Deleted \("now")"),
            "A clock skewed into the future reads as now"
        )
    }

    func testRecycleBinRestoreNestedItemsAndDestinationVisibility() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)
        let group = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Social" })
        let entry = try XCTUnwrap(group.entries.first)
        try vm.createGroup(named: "Recovery Child", in: group.id)
        let child = try XCTUnwrap(vm.group(withID: group.id)?.groups.first { $0.name == "Recovery Child" })
        try vm.deleteGroup(group.id, sendToRecycleBin: true)
        let binID = try XCTUnwrap(vm.currentRootGroup?.recycleBinUUID)
        let item = DatabaseViewModel.RecycleBinItem.group(group.id)
        XCTAssertEqual(vm.originalRestoreDestination(for: item), rootID)
        XCTAssertNil(vm.originalRestoreDestination(for: .entry(entry.id)))
        let destinations = Set(vm.restoreDestinationOptions(for: item).map(\.id))
        XCTAssertTrue(destinations.isDisjoint(with: [binID, group.id, child.id]))
        XCTAssertTrue(vm.canRestore(.group(child.id)))
        XCTAssertFalse(vm.canRestore(.group(binID)))
        XCTAssertThrowsError(try vm.restore(item, toGroupID: child.id))
        XCTAssertThrowsError(try vm.restore(.entry(entry.id), toGroupID: binID))

        let work = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        try vm.setGroupExcludedFromAutoFill(true, groupID: work.id)
        try vm.restore(.entry(entry.id), toGroupID: work.id)
        vm.searchText = entry.title
        XCTAssertFalse(vm.searchResults.contains { $0.id == entry.id })
        XCTAssertFalse(DatabaseViewModel.credentialStoreEntries(from: try XCTUnwrap(vm.currentRootGroup)).contains { $0.id == entry.id })
        try vm.restore(.group(child.id), toGroupID: rootID)
        try vm.restore(item, toGroupID: rootID)
        XCTAssertFalse(vm.isGroupInRecycleBin(groupID: group.id))
        XCTAssertFalse(vm.isGroupInRecycleBin(groupID: child.id))
        XCTAssertEqual(Set(vm.group(withID: group.id)?.entries.map(\.id) ?? []), Set(group.entries.map(\.id)).subtracting([entry.id]))
        XCTAssertThrowsError(try vm.restore(item, toGroupID: rootID))
    }

    func testRecycleBinRestoreMissingParentPickerCancellationAndStaleRequests() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        let entry = try XCTUnwrap(parent.entries.first)
        try vm.deleteEntry(entry.id, sendToRecycleBin: true)
        try vm.deleteGroup(parent.id, sendToRecycleBin: false)
        let item = DatabaseViewModel.RecycleBinItem.entry(entry.id)
        XCTAssertNil(vm.originalRestoreDestination(for: item))
        let revision = vm.contentRevision
        let edits = vm.draft?.pendingEdits
        XCTAssertFalse(PendingMove.restore(item).destinationOptions(viewModel: vm).isEmpty)
        XCTAssertEqual(vm.contentRevision, revision)
        XCTAssertEqual(vm.draft?.pendingEdits, edits)
        XCTAssertThrowsError(try vm.restore(item, toGroupID: parent.id))
        XCTAssertEqual(vm.contentRevision, revision)
        DatabaseListStore.testUpsert(vm.databaseReference)
        vm.setReadOnly(true)
        XCTAssertFalse(vm.canRestore(item))
        XCTAssertThrowsError(try vm.restore(item, toGroupID: try XCTUnwrap(vm.visibleRootGroupID)))
        XCTAssertEqual(vm.contentRevision, revision)
        vm.setReadOnly(false)
        vm.discardDraft()
        vm.lock()
        XCTAssertFalse(vm.canRestore(item))
        XCTAssertTrue(vm.restoreDestinationOptions(for: item).isEmpty)
        XCTAssertThrowsError(try vm.restore(item, toGroupID: parent.id))
    }

    func testRecycleBinRestoreFailureRetainsDraftAndRetryWritesOnce() async throws {
        actor Attempts {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let attempts = Attempts()
        let vm = try makeViewModel(localSaveOperation: { draft, reference, key, hash, reconciled, newKey, settings in
            if await attempts.next() == 2 { throw CocoaError(.fileWriteNoPermission) }
            return try await LocalDatabaseSaver.save(
                draft: draft, reference: reference, compositeKey: key, openTimeSHA512: hash,
                reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings
            )
        })
        await vm.unlock(password: fixturePassword)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        let entry = try XCTUnwrap(parent.entries.first)
        try vm.deleteEntry(entry.id, sendToRecycleBin: true)
        try await vm.save()
        try vm.restore(.entry(entry.id), toGroupID: parent.id)
        await vm.saveHandlingError()
        XCTAssertNotNil(vm.saveError)
        XCTAssertTrue(vm.isDirty)
        XCTAssertTrue(vm.group(withID: parent.id)?.entries.contains { $0.id == entry.id } == true)
        await vm.saveHandlingError()
        XCTAssertFalse(vm.isDirty)
        vm.lock()
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.group(withID: parent.id)?.entries.filter { $0.id == entry.id }.count, 1)
    }

    func testRecycleBinRestoreGroupKeepsNameWhenOriginalParentHasNewSibling() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)
        let group = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Social" })
        try vm.deleteGroup(group.id, sendToRecycleBin: true)
        try vm.createGroup(named: group.name, in: rootID)
        XCTAssertEqual(vm.originalRestoreDestination(for: .group(group.id)), rootID)
        try vm.restore(.group(group.id), toGroupID: rootID)
        XCTAssertEqual(vm.visibleRootGroup?.groups.filter { $0.name == group.name }.count, 2)
        XCTAssertEqual(vm.group(withID: group.id)?.allEntries.map(\.id), group.allEntries.map(\.id))
    }

    func testMoveEntryMovesItBetweenGroupsAndMarksDirty() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let entry = try XCTUnwrap(socialGroup.entries.first)

        try vm.moveEntry(entryID: entry.id, toGroupID: workGroup.id)

        XCTAssertTrue(vm.group(withID: workGroup.id)?.entries.contains(where: { $0.id == entry.id }) == true)
        XCTAssertFalse(vm.group(withID: socialGroup.id)?.entries.contains(where: { $0.id == entry.id }) == true)
        XCTAssertEqual(vm.folderPath(forEntryID: entry.id), "Work")
        XCTAssertTrue(vm.isDirty)
    }

    func testMoveEntryToItsCurrentParentIsANoOp() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let entry = try XCTUnwrap(socialGroup.entries.first)

        try vm.moveEntry(entryID: entry.id, toGroupID: socialGroup.id)

        XCTAssertFalse(vm.isDirty)
    }

    // MARK: - Moving several entries together (#186)

    func testMoveEntriesMovesEntriesFromSeveralGroupsAndSavesThemOnce() async throws {
        let recorder = SavedDraftRecorder()
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, _, _, _, _ in
                await recorder.record(editCount: draft.pendingEdits.count)
                return .saved(newSHA512: Data("saved".utf8))
            }
        )
        await vm.unlock(password: fixturePassword)

        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let emptyGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Empty" }))
        let moved = Array(socialGroup.entries.prefix(2)) + Array(workGroup.entries.prefix(1))
        XCTAssertEqual(moved.count, 3)
        let contentRevision = vm.contentRevision

        try vm.moveEntries(entryIDs: Set(moved.map(\.id)), toGroupID: emptyGroup.id)

        XCTAssertEqual(vm.contentRevision, contentRevision + 1, "the tree must be rebuilt once, not per entry")
        XCTAssertEqual(vm.group(withID: emptyGroup.id)?.entries.map(\.id), moved.map(\.id))
        XCTAssertEqual(vm.group(withID: socialGroup.id)?.entries.count, socialGroup.entries.count - 2)
        XCTAssertEqual(vm.group(withID: workGroup.id)?.entries.count, workGroup.entries.count - 1)
        XCTAssertTrue(moved.allSatisfy { vm.folderPath(forEntryID: $0.id) == "Empty" })
        XCTAssertTrue(vm.isDirty)

        await vm.saveHandlingError()

        let editCounts = await recorder.editCounts
        XCTAssertEqual(editCounts, [3], "one save must write all three moves")
        XCTAssertFalse(vm.isDirty)
        XCTAssertNil(vm.saveError)
    }

    // MARK: - Derived state rebuilds

    private struct DerivedStateSnapshot: Equatable {
        let allEntryIDs: [UUID]
        let tags: [String]
        let tagEntryIDs: [[UUID]]
        let counts: DatabaseCollectionCounts
        let groupEntryCounts: [Int]
        let folderPaths: [String?]
        let searchResultIDs: [UUID]
    }

    private func derivedStateSnapshot(_ vm: DatabaseViewModel) -> DerivedStateSnapshot {
        let tags = vm.allTags.sorted()
        let entries = vm.allEntries
        func groupIDs(in group: KPGroup) -> [UUID] { [group.id] + group.groups.flatMap(groupIDs(in:)) }
        let groupIDs = vm.currentRootGroup.map(groupIDs(in:)) ?? []
        return DerivedStateSnapshot(
            allEntryIDs: entries.map(\.id),
            tags: tags,
            tagEntryIDs: tags.map { vm.entries(withTag: $0).map(\.id) },
            counts: vm.collectionCounts,
            groupEntryCounts: groupIDs.map(vm.entryCount(forGroupID:)),
            folderPaths: entries.map { vm.folderPath(forEntryID: $0.id) },
            searchResultIDs: vm.entries(matching: "e").map(\.id)
        )
    }

    /// Rebuilds the derived state from scratch and returns what it reads then.
    private func freshlyRebuiltSnapshot(_ vm: DatabaseViewModel) -> DerivedStateSnapshot {
        vm.searchesProtectedFields.toggle()
        vm.searchesProtectedFields.toggle()
        return derivedStateSnapshot(vm)
    }

    func testUnlockAppliesIndexesBuiltWithTheParseInsteadOfRebuilding() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertEqual(vm.derivedStateRebuildCount, 0)
        XCTAssertFalse(vm.allEntries.isEmpty)
        let unlocked = derivedStateSnapshot(vm)
        XCTAssertEqual(unlocked, freshlyRebuiltSnapshot(vm))
    }

    /// The unlock reads the setting before the read and parse, so a change
    /// while the read is held leaves its prebuilt indexes stale: they must be
    /// rebuilt rather than search protected fields the user just excluded, or
    /// miss ones they just included.
    func testUnlockRebuildsWhenProtectedFieldSearchChangedDuringTheParse() async throws {
        let key = try KDBXTestFixture.test.compositeKey(in: Bundle(for: Self.self))
        let session = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: Data(contentsOf: fixtureURL()), compositeKey: key, sessionKey: session)
        let root = parsed.rootGroup
        let visible = TestDatabaseSupport.visibleRootGroupID(in: root) == root.id ? root : root.groups[0]
        let protectedEntry = KPEntry(title: "Zq Bank", username: "zq-protected-user", notes: "zq protected note",
                                     protectedStringKeys: ["UserName", "Notes"])
        visible.entries.append(protectedEntry)
        let data = try KDBXWriter.write(rootGroup: root, meta: parsed.meta, compositeKey: key,
                                        header: parsed.header, sessionKey: session, kdfPolicy: .mainApp)
        let url = try fixtureURL()

        for searchedAtStart in [true, false] {
            let gate = OpenGate()
            let vm = DatabaseViewModel(
                databaseReference: try makeReference(),
                localDatabaseReadOperation: { _ in
                    await gate.hold()
                    return DatabaseViewModel.LocalDatabaseReadResult(url: url, data: data)
                }
            )
            vm.searchesProtectedFields = searchedAtStart
            let unlock = Task { await vm.unlock(password: fixturePassword) }
            await gate.waitUntilHeld()
            vm.searchesProtectedFields = !searchedAtStart
            await gate.release()
            await unlock.value

            XCTAssertEqual(vm.state, .unlocked)
            XCTAssertEqual(vm.derivedStateRebuildCount, 1, "stale prebuilt indexes must be rebuilt once")
            let expected = searchedAtStart ? [] : [protectedEntry.id]
            for query in ["zq-protected-user", "zq protected note"] {
                XCTAssertEqual(vm.entries(matching: query).map(\.id), expected, "\(query), setting now \(!searchedAtStart)")
            }
            XCTAssertEqual(vm.entries(matching: "Zq Bank").map(\.id), [protectedEntry.id])
            XCTAssertEqual(derivedStateSnapshot(vm), freshlyRebuiltSnapshot(vm))
            vm.lock()
        }
    }

    func testSaveReusesTheIndexesBuiltWhenTheEditWasStaged() async throws {
        let vm = try makeViewModel(localSaveOperation: { _, _, _, _, _, _, _ in .saved(newSHA512: Data("saved".utf8)) })
        await vm.unlock(password: fixturePassword)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        let rebuildsBefore = vm.derivedStateRebuildCount

        let entryID = try vm.createEntry(parentGroupID: parent.id, draft: EntryDraftPayload(title: "Staged entry"))
        XCTAssertEqual(vm.derivedStateRebuildCount, rebuildsBefore + 1)
        let staged = derivedStateSnapshot(vm)
        let revision = vm.contentRevision

        try await vm.save()

        XCTAssertFalse(vm.isDirty)
        XCTAssertNil(vm.draft)
        XCTAssertEqual(vm.derivedStateRebuildCount, rebuildsBefore + 1, "a save must not rebuild the tree it just indexed")
        XCTAssertGreaterThan(vm.contentRevision, revision)
        XCTAssertEqual(vm.entry(withID: entryID)?.title, "Staged entry")
        XCTAssertEqual(derivedStateSnapshot(vm), staged)
        XCTAssertEqual(staged, freshlyRebuiltSnapshot(vm))
    }

    func testSaveRebuildsForEditsStagedWhileItWasInFlight() async throws {
        let gate = AsyncGate()
        let started = expectation(description: "save started")
        let recorder = SavedDraftRecorder()
        let vm = try makeViewModel(localSaveOperation: { draft, _, _, _, _, _, _ in
            await recorder.record(editCount: draft.pendingEdits.count)
            if draft.pendingEdits.count == 1 { await gate.pause(started: started) }
            return .saved(newSHA512: Data("saved".utf8))
        })
        await vm.unlock(password: fixturePassword)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        _ = try vm.createEntry(parentGroupID: parent.id, draft: EntryDraftPayload(title: "First"))
        let save = Task { try await vm.save() }
        await fulfillment(of: [started], timeout: 5)
        let lateID = try vm.createEntry(parentGroupID: parent.id, draft: EntryDraftPayload(title: "Late"))
        await gate.resume()
        try await save.value

        XCTAssertFalse(vm.isDirty)
        let editCounts = await recorder.editCounts
        XCTAssertEqual(editCounts, [1, 2])
        XCTAssertEqual(vm.entry(withID: lateID)?.title, "Late")
        XCTAssertEqual(derivedStateSnapshot(vm), freshlyRebuiltSnapshot(vm))
    }

    func testDiscardRebuildsOnceOverTheSavedTree() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let saved = derivedStateSnapshot(vm)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        _ = try vm.createEntry(parentGroupID: parent.id, draft: EntryDraftPayload(title: "Discarded"))
        let rebuildsBefore = vm.derivedStateRebuildCount

        vm.discardDraft()

        XCTAssertEqual(vm.derivedStateRebuildCount, rebuildsBefore + 1)
        XCTAssertEqual(derivedStateSnapshot(vm), saved)
    }

    func testLockDoesNotRebuildTheTreeItIsTearingDown() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        _ = try vm.createEntry(parentGroupID: parent.id, draft: EntryDraftPayload(title: "Unsaved"))
        let rebuildsBefore = vm.derivedStateRebuildCount
        let revision = vm.contentRevision

        vm.lockRequest(force: true)

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.derivedStateRebuildCount, rebuildsBefore)
        XCTAssertGreaterThan(vm.contentRevision, revision)
        XCTAssertTrue(vm.allEntries.isEmpty)
        XCTAssertTrue(vm.allTags.isEmpty)
        XCTAssertTrue(vm.entries(matching: "e").isEmpty)
    }

    func testMoveEntriesKeepsTheTreeOrderWhateverOrderTheyWerePickedIn() async throws {
        let first = KPEntry(title: "First")
        let second = KPEntry(title: "Second")
        let third = KPEntry(title: "Third")
        let resident = KPEntry(title: "Resident")
        let destination = KPGroup(name: "Destination", entries: [resident])
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Source", entries: [first, second, third]),
            destination,
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        try vm.moveEntries(entryIDs: [third.id, first.id], toGroupID: destination.id)

        XCTAssertEqual(
            vm.group(withID: destination.id)?.entries.map(\.title),
            ["Resident", "First", "Third"]
        )
    }

    func testMoveEntriesSkipsWhatCannotMoveAndMovesTheRest() async throws {
        let movable = KPEntry(title: "Movable")
        let recycled = KPEntry(title: "Recycled")
        let resident = KPEntry(title: "Resident")
        let destination = KPGroup(name: "Destination", entries: [resident])
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Source", entries: [movable, recycled]),
            destination,
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        try vm.deleteEntry(recycled.id, sendToRecycleBin: true)

        try vm.moveEntries(
            entryIDs: [movable.id, recycled.id, resident.id, UUID()],
            toGroupID: destination.id
        )

        XCTAssertEqual(vm.group(withID: destination.id)?.entries.map(\.title), ["Resident", "Movable"])
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: recycled.id), "a recycled entry comes back through restore")
    }

    func testMoveEntriesWithNothingToMoveLeavesTheDatabaseUnchanged() async throws {
        let resident = KPEntry(title: "Resident")
        let recycled = KPEntry(title: "Recycled")
        let destination = KPGroup(name: "Destination", entries: [resident])
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Source", entries: [recycled]),
            destination,
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        try vm.deleteEntry(recycled.id, sendToRecycleBin: true)
        let pendingEdits = vm.draft?.pendingEdits
        let contentRevision = vm.contentRevision

        try vm.moveEntries(entryIDs: [], toGroupID: destination.id)
        try vm.moveEntries(entryIDs: [resident.id, recycled.id, UUID()], toGroupID: destination.id)
        try vm.moveEntries(entryIDs: [resident.id], toGroupID: UUID())

        XCTAssertEqual(vm.draft?.pendingEdits, pendingEdits)
        XCTAssertEqual(vm.contentRevision, contentRevision)
    }

    func testRecycleEntriesSendsThemToTheBinInOneChangeAndSkipsTheRest() async throws {
        let first = KPEntry(title: "First")
        let second = KPEntry(title: "Second")
        let kept = KPEntry(title: "Kept")
        let alreadyRecycled = KPEntry(title: "Already Recycled")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "One", entries: [first, kept, alreadyRecycled]),
            KPGroup(name: "Two", entries: [second]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        try vm.deleteEntry(alreadyRecycled.id, sendToRecycleBin: true)
        vm.workspace.selectedEntryID = second.id
        let contentRevision = vm.contentRevision

        try vm.recycleEntries(entryIDs: [first.id, second.id, alreadyRecycled.id, UUID()])

        XCTAssertEqual(vm.contentRevision, contentRevision + 1, "the tree must be rebuilt once, not per entry")
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: first.id))
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: second.id))
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: alreadyRecycled.id))
        XCTAssertFalse(vm.isEntryInRecycleBin(entryID: kept.id))
        XCTAssertNil(vm.workspace.selectedEntryID, "a recycled entry must not stay open in the detail column")
    }

    func testMoveEntriesNeverMovesIntoTheRecycleBin() async throws {
        let movable = KPEntry(title: "Movable")
        let recycledGroup = KPGroup(name: "Recycled Group")
        let source = KPGroup(name: "Source", entries: [movable])
        let root = KPGroup(name: "Root", groups: [source, recycledGroup])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        try vm.deleteGroup(recycledGroup.id, sendToRecycleBin: true)
        let recycleBinID = try XCTUnwrap(vm.currentRootGroup?.recycleBinUUID)
        XCTAssertTrue(vm.isGroupInRecycleBin(groupID: recycledGroup.id))
        let pendingEdits = vm.draft?.pendingEdits

        try vm.moveEntries(entryIDs: [movable.id], toGroupID: recycleBinID)
        try vm.moveEntries(entryIDs: [movable.id], toGroupID: recycledGroup.id)

        XCTAssertEqual(vm.group(withID: source.id)?.entries.map(\.id), [movable.id])
        XCTAssertEqual(vm.draft?.pendingEdits, pendingEdits)
    }

    func testMoveDestinationOptionsForSeveralEntriesFlagAParentOnlyWhenTheyShareIt() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let recycledEntry = try XCTUnwrap(workGroup.entries.last)
        try vm.deleteEntry(recycledEntry.id, sendToRecycleBin: true)
        let recycleBinID = try XCTUnwrap(vm.currentRootGroup?.recycleBinUUID)
        let socialIDs = Set(socialGroup.entries.prefix(2).map(\.id))
        let workEntry = try XCTUnwrap(workGroup.entries.first)

        let shared = vm.moveDestinationOptions(forEntryIDs: socialIDs)
        XCTAssertEqual(shared.filter(\.isCurrentParent).map(\.id), [socialGroup.id])
        XCTAssertFalse(shared.contains(where: { $0.id == recycleBinID }))
        XCTAssertEqual(shared.map(\.id), vm.moveDestinationOptions(forEntryID: workEntry.id).map(\.id))

        let mixed = vm.moveDestinationOptions(forEntryIDs: socialIDs.union([workEntry.id]))
        XCTAssertTrue(mixed.allSatisfy { $0.isCurrentParent == false })
        XCTAssertEqual(mixed.map(\.id), shared.map(\.id))

        XCTAssertEqual(vm.moveDestinationOptions(forEntryIDs: []), [])
        XCTAssertEqual(vm.moveDestinationOptions(forEntryIDs: [UUID()]), [])
    }

    func testAnEntrySelectionFollowsTheTreeAndEndsWithTheSession() async throws {
        let kept = KPEntry(title: "Kept")
        let recycled = KPEntry(title: "Recycled")
        let deleted = KPEntry(title: "Deleted")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Source", entries: [kept, recycled, deleted]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        vm.workspace.beginEntrySelection(with: kept.id)
        vm.workspace.toggleEntrySelection(recycled.id)
        vm.workspace.toggleEntrySelection(deleted.id)

        try vm.deleteEntry(recycled.id, sendToRecycleBin: true)
        try vm.deleteEntry(deleted.id, sendToRecycleBin: false)

        XCTAssertEqual(vm.workspace.entrySelection, [kept.id])

        vm.lock()

        XCTAssertNil(vm.workspace.entrySelection)
    }

    func testMoveEntriesIsRefusedAndSelectionEndsOnceTheDatabaseIsReadOnly() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let emptyGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Empty" }))
        let picked = Array(socialGroup.entries.prefix(2))
        vm.workspace.beginEntrySelection(with: picked[0].id)
        vm.workspace.toggleEntrySelection(picked[1].id)

        DatabaseListStore.testUpsert(vm.databaseReference)
        vm.setReadOnly(true)

        XCTAssertNil(vm.workspace.entrySelection, "a selection only exists to move entries")
        XCTAssertThrowsError(
            try vm.moveEntries(entryIDs: Set(picked.map(\.id)), toGroupID: emptyGroup.id)
        ) { error in
            XCTAssertEqual(error as? SaveError, .databaseIsReadOnly)
        }
        XCTAssertNil(vm.draft, "a refused move must not leave a staged change behind")
        XCTAssertFalse(vm.isDirty)
        XCTAssertEqual(vm.group(withID: socialGroup.id)?.entries.map(\.id), socialGroup.entries.map(\.id))
        XCTAssertEqual(vm.group(withID: emptyGroup.id)?.entries.count, 0)
    }

    func testSingleSelectionCommandsAreWithheldAndDeleteTakesThePicksWhileEntriesAreBeingPicked() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let opened = socialGroup.entries[0]
        let checked = socialGroup.entries[1]
        vm.workspace.selectedGroupID = socialGroup.id
        vm.workspace.selectedEntryID = opened.id
        XCTAssertTrue(vm.canEditSelectedEntry)
        XCTAssertEqual(vm.deletableSelection, .entry(opened.id))

        // Open one entry, start picking, check another, uncheck the first:
        // the commands must not fall back on the entry still shown in detail.
        vm.workspace.beginEntrySelection(with: opened.id)
        vm.workspace.toggleEntrySelection(checked.id)
        vm.workspace.toggleEntrySelection(opened.id)
        XCTAssertEqual(vm.workspace.entrySelection, [checked.id])
        XCTAssertEqual(vm.workspace.selectedEntryID, opened.id)

        XCTAssertNil(vm.workspace.commandEntryID)
        XCTAssertFalse(vm.canEditSelectedEntry)
        XCTAssertEqual(vm.deletableSelection, .entries([checked.id]), "Delete takes the picks, not the open entry")
        vm.requestEntryEdit()
        vm.requestDeleteSelection()
        XCTAssertEqual(vm.workspace.editEntryRequestID, 0)
        XCTAssertEqual(vm.workspace.deleteSelectionRequestID, 1)

        // With no entry open, Delete must not reach for the selected group.
        vm.workspace.selectedEntryID = nil
        XCTAssertEqual(vm.workspace.selectedGroupID, socialGroup.id)
        XCTAssertEqual(vm.deletableSelection, .entries([checked.id]))
        vm.workspace.toggleEntrySelection(checked.id)
        XCTAssertNil(vm.deletableSelection, "No picks, nothing to delete")

        vm.workspace.endEntrySelection()
        XCTAssertEqual(vm.deletableSelection, .group(socialGroup.id))
        vm.workspace.selectedEntryID = opened.id
        XCTAssertEqual(vm.workspace.commandEntryID, opened.id)
        XCTAssertTrue(vm.canEditSelectedEntry)
        XCTAssertEqual(vm.deletableSelection, .entry(opened.id))
    }

    func testThePickedDestinationMovesAndSavesTheSelectionAndLeavesSelectionMode() async throws {
        let saved = expectation(description: "the move is saved")
        let recorder = SavedDraftRecorder()
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, _, _, _, _ in
                await recorder.record(editCount: draft.pendingEdits.count)
                saved.fulfill()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )
        await vm.unlock(password: fixturePassword)
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let emptyGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Empty" }))
        let picked = Array(socialGroup.entries.prefix(2))
        vm.workspace.beginEntrySelection(with: picked[0].id)
        vm.workspace.toggleEntrySelection(picked[1].id)
        let pending = PendingMove.entries(try XCTUnwrap(vm.workspace.entrySelection))

        XCTAssertEqual(
            pending.destinationOptions(viewModel: vm),
            vm.moveDestinationOptions(forEntryIDs: Set(picked.map(\.id)))
        )
        pending.apply(destinationGroupID: emptyGroup.id, viewModel: vm)

        XCTAssertEqual(vm.group(withID: emptyGroup.id)?.entries.map(\.id), picked.map(\.id))
        XCTAssertNil(vm.workspace.entrySelection)
        await fulfillment(of: [saved], timeout: 30)
        let editCounts = await recorder.editCounts
        XCTAssertEqual(editCounts, [2])
        XCTAssertNil(vm.saveError)
    }

    func testAConflictedSaveKeepsTheMovedEntriesInTheDraft() async throws {
        let remoteData = Data("remote".utf8)
        let remoteHash = FileDigest.sha512(remoteData)
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: remoteHash, remoteData: remoteData)
            }
        )
        await vm.unlock(password: fixturePassword)
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let emptyGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Empty" }))
        let movedIDs = Set(socialGroup.entries.prefix(2).map(\.id))

        try vm.moveEntries(entryIDs: movedIDs, toGroupID: emptyGroup.id)
        await vm.saveHandlingError()

        XCTAssertEqual(vm.saveConflict, SaveConflict(remoteSHA512: remoteHash, remoteData: remoteData))
        XCTAssertTrue(vm.isDirty)
        XCTAssertEqual(Set(vm.group(withID: emptyGroup.id)?.entries.map(\.id) ?? []), movedIDs)
    }

    func testAFailedSaveKeepsTheMovedEntriesInTheDraftAndReportsTheError() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                throw SaveError.databaseLocationUnavailable
            }
        )
        await vm.unlock(password: fixturePassword)
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let emptyGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Empty" }))
        let movedIDs = Set(socialGroup.entries.prefix(2).map(\.id))

        try vm.moveEntries(entryIDs: movedIDs, toGroupID: emptyGroup.id)
        await vm.saveHandlingError()

        XCTAssertNotNil(vm.saveError)
        XCTAssertTrue(vm.isDirty)
        XCTAssertEqual(Set(vm.group(withID: emptyGroup.id)?.entries.map(\.id) ?? []), movedIDs)
    }

    func testASaveRightAfterAFailedSaveDoesNotAskForAReview() async throws {
        let suiteName = "DatabaseViewModelTests.reviewPrompt"
        let reviewDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        reviewDefaults.removePersistentDomain(forName: suiteName)
        let promptCounter = ReviewPromptCounter()
        let original = (
            defaults: ReviewPromptService.defaults,
            minimumSuccessfulSaves: ReviewPromptService.minimumSuccessfulSaves,
            minimumSuccessfulAutoFills: ReviewPromptService.minimumSuccessfulAutoFills,
            version: ReviewPromptService.currentVersion,
            isAppStoreBuild: ReviewPromptService.isAppStoreBuild,
            suppressed: ReviewPromptService.isSuppressedForUITesting,
            requestReviewHandler: ReviewPromptService.requestReviewHandler
        )
        ReviewPromptService.defaults = reviewDefaults
        ReviewPromptService.minimumSuccessfulSaves = 1
        // The unlock below may prompt from the shared AutoFill count that
        // other tests leave behind; only the saves are under test here.
        ReviewPromptService.minimumSuccessfulAutoFills = .max
        ReviewPromptService.currentVersion = "1.0"
        ReviewPromptService.isAppStoreBuild = true
        ReviewPromptService.isSuppressedForUITesting = false
        ReviewPromptService.requestReviewHandler = { promptCounter.count += 1 }
        defer {
            ReviewPromptService.defaults = original.defaults
            ReviewPromptService.minimumSuccessfulSaves = original.minimumSuccessfulSaves
            ReviewPromptService.minimumSuccessfulAutoFills = original.minimumSuccessfulAutoFills
            ReviewPromptService.currentVersion = original.version
            ReviewPromptService.isAppStoreBuild = original.isAppStoreBuild
            ReviewPromptService.isSuppressedForUITesting = original.suppressed
            ReviewPromptService.requestReviewHandler = original.requestReviewHandler
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let outcome = SaveOutcomeSwitch()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                if await outcome.takeFailure() { throw SaveError.databaseLocationUnavailable }
                return .saved(newSHA512: Data("saved".utf8))
            }
        )
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(promptCounter.count, 0, "Unlock must not consume the save review prompt")
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let emptyGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Empty" }))
        let entries = Array(socialGroup.entries.prefix(2))

        try vm.moveEntries(entryIDs: [entries[0].id], toGroupID: emptyGroup.id)
        await vm.saveHandlingError()
        XCTAssertNotNil(vm.saveError)
        vm.clearSaveError()

        await vm.saveHandlingError()
        XCTAssertNil(vm.saveError)
        XCTAssertEqual(promptCounter.count, 0, "The save that recovers from an error must not prompt")

        try vm.moveEntries(entryIDs: [entries[1].id], toGroupID: emptyGroup.id)
        await vm.saveHandlingError()
        XCTAssertEqual(promptCounter.count, 1, "The next clean save may prompt")
    }

    /// The moves through the real save path, read back from the encrypted file.
    func testMovedEntriesSurviveSaveAndReopen() async throws {
        let password = "multi move save password"
        let created = try await DatabaseCreationService.create(
            request: DatabaseCreationRequest(
                displayName: "Multi Move Persistence",
                destination: .appOnlyAcknowledged,
                password: password
            )
        )
        let vm = DatabaseViewModel(createdDatabase: created)
        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Source", in: rootGroupID)
        try vm.createGroup(named: "Destination", in: rootGroupID)
        let sourceID = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Source" })?.id)
        let destinationID = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Destination" })?.id)
        let titles = ["Moved One", "Moved Two", "Stays Behind"]
        for title in titles {
            _ = try vm.createEntry(
                parentGroupID: sourceID,
                draft: EntryDraftPayload(title: title, username: "user", password: "secret", url: "")
            )
        }
        try await vm.save()
        let movedIDs = Set(try XCTUnwrap(vm.group(withID: sourceID)).entries.prefix(2).map(\.id))

        try vm.moveEntries(entryIDs: movedIDs, toGroupID: destinationID)
        try await vm.save()

        let cachedURL = try XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: created.reference))
        let parsed = try KDBXParser.parse(
            data: Data(contentsOf: cachedURL),
            password: password,
            sessionKey: SymmetricKey(size: .bits256)
        )
        // The parser wraps the file's root group in a synthetic one.
        let savedRoot = try XCTUnwrap(parsed.groups.first)
        XCTAssertEqual(
            savedRoot.groups.first(where: { $0.name == "Destination" })?.entries.map(\.title),
            ["Moved One", "Moved Two"]
        )
        XCTAssertEqual(
            savedRoot.groups.first(where: { $0.name == "Source" })?.entries.map(\.title),
            ["Stays Behind"]
        )
        XCTAssertFalse(vm.isDirty)
    }

    func testMoveGroupReparentsAndDerivedStateFollows() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let socialEntry = try XCTUnwrap(socialGroup.entries.first)

        try vm.moveGroup(groupID: socialGroup.id, toGroupID: workGroup.id)

        XCTAssertTrue(vm.group(withID: workGroup.id)?.groups.contains(where: { $0.id == socialGroup.id }) == true)
        XCTAssertFalse(vm.visibleRootGroup?.groups.contains(where: { $0.id == socialGroup.id }) == true)
        XCTAssertNotNil(vm.group(withID: socialGroup.id))
        XCTAssertEqual(vm.folderPath(forEntryID: socialEntry.id), "Work / Social")
        XCTAssertTrue(vm.isDirty)
    }

    func testMoveGroupRefusesSelfDescendantAndRecycleBinInTheModel() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Parent", in: rootID)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Parent" })
        try vm.createGroup(named: "Child", in: parent.id)
        let child = try XCTUnwrap(vm.group(withID: parent.id)?.groups.first)
        let work = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        try vm.deleteEntry(try XCTUnwrap(work.entries.first).id, sendToRecycleBin: true)
        let bin = try XCTUnwrap(vm.recycleBinGroup)
        let revision = vm.contentRevision
        try vm.moveGroup(groupID: parent.id, toGroupID: parent.id)
        XCTAssertThrowsError(try vm.moveGroup(groupID: parent.id, toGroupID: child.id))
        try vm.moveGroup(groupID: parent.id, toGroupID: bin.id)
        XCTAssertEqual(vm.contentRevision, revision)
        XCTAssertTrue(vm.group(withID: rootID)?.groups.contains { $0.id == parent.id } == true)
        XCTAssertTrue(vm.group(withID: parent.id)?.groups.contains { $0.id == child.id } == true)
        XCTAssertFalse(vm.group(withID: bin.id)?.groups.contains { $0.id == parent.id } == true)
        vm.lockRequest(force: true)
    }

    func testMoveGroupToItsCurrentParentIsANoOp() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))

        try vm.moveGroup(groupID: socialGroup.id, toGroupID: rootGroupID)
        try vm.moveGroup(groupID: socialGroup.id, toGroupID: socialGroup.id)

        XCTAssertFalse(vm.isDirty)
    }

    func testMoveDestinationOptionsExcludeRecycleBinAndFlagCurrentParent() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        // Recycling an entry is what creates the bin in this fixture.
        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let recycledEntry = try XCTUnwrap(workGroup.entries.first)
        try vm.deleteEntry(recycledEntry.id, sendToRecycleBin: true)
        let recycleBinID = try XCTUnwrap(vm.currentRootGroup?.recycleBinUUID)

        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let entry = try XCTUnwrap(socialGroup.entries.first)

        let options = vm.moveDestinationOptions(forEntryID: entry.id)

        XCTAssertFalse(options.contains(where: { $0.id == recycleBinID }))
        XCTAssertEqual(options.first?.id, vm.visibleRootGroupID)
        XCTAssertEqual(options.first(where: { $0.isCurrentParent })?.id, socialGroup.id)
        XCTAssertEqual(options.filter(\.isCurrentParent).count, 1)
    }

    func testGroupDestinationOptionsExcludeRecycleBinAndFlagTheCurrentDestination() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        // Recycling an entry is what creates the bin in this fixture.
        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let recycledEntry = try XCTUnwrap(workGroup.entries.first)
        try vm.deleteEntry(recycledEntry.id, sendToRecycleBin: true)
        let recycleBinID = try XCTUnwrap(vm.currentRootGroup?.recycleBinUUID)

        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))

        let options = vm.groupDestinationOptions(currentGroupID: socialGroup.id)

        XCTAssertFalse(options.contains(where: { $0.id == recycleBinID }))
        XCTAssertEqual(options.first?.id, vm.visibleRootGroupID)
        XCTAssertEqual(options.filter(\.isCurrentParent).map(\.id), [socialGroup.id])
        // A form with no destination yet simply flags nothing.
        XCTAssertTrue(vm.groupDestinationOptions(currentGroupID: nil).allSatisfy { $0.isCurrentParent == false })
    }

    func testAutoFillDestinationGroupFollowsTheSettingAndFallsBackWithoutRepointingIt() async throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.autoFillDestinationGroup?.id, vm.visibleRootGroupID)

        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        vm.setAutoFillDestinationGroupID(socialGroup.id)

        XCTAssertEqual(vm.autoFillDestinationGroup?.id, socialGroup.id)
        XCTAssertEqual(vm.databaseReference.autoFillDestinationGroupID, socialGroup.id)

        try vm.deleteGroup(socialGroup.id, sendToRecycleBin: true)

        XCTAssertEqual(vm.autoFillDestinationGroup?.id, vm.visibleRootGroupID)
        var stored = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        XCTAssertEqual(stored.autoFillDestinationGroupID, socialGroup.id)

        // The picker displays the resolved root fallback, but must compare its
        // disabled row with the persisted preference. Otherwise root looks
        // selected and cannot replace the stale UUID.
        let options = vm.groupDestinationOptions(currentGroupID: vm.databaseReference.autoFillDestinationGroupID)
        XCTAssertTrue(options.allSatisfy { $0.isCurrentParent == false })
        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        vm.setAutoFillDestinationGroupID(rootGroupID)

        stored = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        XCTAssertEqual(stored.autoFillDestinationGroupID, rootGroupID)
        XCTAssertEqual(vm.autoFillDestinationGroup?.id, rootGroupID)
    }

    func testMoveDestinationOptionsExcludeTheMovedGroupsOwnSubtree() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Outer", in: rootGroupID)
        let outer = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Outer" }))
        try vm.createGroup(named: "Inner", in: outer.id)
        let inner = try XCTUnwrap(vm.group(withID: outer.id)?.groups.first)

        let options = vm.moveDestinationOptions(forGroupID: outer.id)

        XCTAssertFalse(options.contains(where: { $0.id == outer.id }))
        XCTAssertFalse(options.contains(where: { $0.id == inner.id }))
        XCTAssertTrue(options.contains(where: { $0.id == rootGroupID && $0.isCurrentParent }))
        XCTAssertEqual(vm.moveDestinationOptions(forGroupID: UUID()), [])
    }

    func testMoveGroupDuplicateNameInDestinationPropagates() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        try vm.createGroup(named: "Projects", in: workGroup.id)
        try vm.createGroup(named: "Projects", in: socialGroup.id)
        let movedGroup = try XCTUnwrap(vm.group(withID: socialGroup.id)?.groups.first(where: { $0.name == "Projects" }))

        XCTAssertThrowsError(
            try vm.moveGroup(groupID: movedGroup.id, toGroupID: workGroup.id)
        ) { error in
            guard case DatabaseDraft.DraftError.duplicateGroupName = error else {
                return XCTFail("Expected duplicateGroupName, got \(error)")
            }
        }
        XCTAssertTrue(vm.group(withID: socialGroup.id)?.groups.contains(where: { $0.id == movedGroup.id }) == true)
    }

    func testDeleteGroupRefreshesCredentialStoreAndMovesGroupToRecycleBin() async throws {
        let vm = try makeViewModel()
        let refreshExpectation = expectation(description: "Credential store refreshed after group recycle")
        var observedEntries: [[KPEntry]] = []

        CredentialIdentityStoreManager.populateObserver = { _, entries in
            observedEntries.append(entries)
            if observedEntries.count == 2 {
                refreshExpectation.fulfill()
            }
        }

        await vm.unlock(password: fixturePassword)

        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let deletedEntryIDs = Set(workGroup.allEntries.map(\.id))

        try vm.deleteGroup(workGroup.id, sendToRecycleBin: true)

        await fulfillment(of: [refreshExpectation], timeout: 30)

        XCTAssertTrue(vm.isGroupInRecycleBin(groupID: workGroup.id))
        XCTAssertTrue(deletedEntryIDs.isDisjoint(with: Set(observedEntries.last?.map(\.id) ?? [])))
    }

    func testDeleteGroupSelectionFallsBackToVisibleRoot() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let entry = try XCTUnwrap(socialGroup.entries.first)

        vm.workspace.selectedGroupID = socialGroup.id
        vm.workspace.selectedEntryID = entry.id

        try vm.deleteGroup(socialGroup.id, sendToRecycleBin: true)

        XCTAssertEqual(vm.workspace.selectedGroupID, vm.visibleRootGroupID)
        XCTAssertNil(vm.workspace.selectedEntryID)
        XCTAssertTrue(vm.isGroupInRecycleBin(groupID: socialGroup.id))
    }

    func testPermanentEntryDeleteKeepsSelectionForDetailViewToClear() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let entry = try XCTUnwrap(socialGroup.entries.first)
        vm.workspace.selectedGroupID = socialGroup.id
        vm.workspace.selectedEntryID = entry.id

        try vm.deleteEntry(entry.id, sendToRecycleBin: false)

        XCTAssertNil(vm.entry(withID: entry.id))
        // The stale selection is kept for the mounted EntryDetailView to clear;
        // clearing it in the delete update would wedge a pushed entry editor.
        XCTAssertEqual(vm.workspace.selectedEntryID, entry.id)
    }

    func testRecyclingSelectedEntryClearsSelection() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let socialGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Social" }))
        let entry = try XCTUnwrap(socialGroup.entries.first)
        vm.workspace.selectedGroupID = socialGroup.id
        vm.workspace.selectedEntryID = entry.id

        try vm.deleteEntry(entry.id, sendToRecycleBin: true)

        XCTAssertNotNil(vm.entry(withID: entry.id))
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: entry.id))
        XCTAssertNil(vm.workspace.selectedEntryID)
    }

    func testHidingGroupFromAutoFillMarksItAndItsSubgroupsExcluded() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Hidden Parent", in: rootGroupID)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Hidden Parent" }))
        try vm.createGroup(named: "Hidden Child", in: parent.id)
        let child = try XCTUnwrap(vm.group(withID: parent.id)?.groups.first)

        XCTAssertFalse(vm.isGroupExcludedFromAutoFill(groupID: parent.id))
        XCTAssertFalse(vm.isGroupExcludedFromAutoFill(groupID: child.id))

        try vm.setGroupExcludedFromAutoFill(true, groupID: parent.id)

        XCTAssertTrue(vm.isGroupExcludedFromAutoFill(groupID: parent.id))
        XCTAssertTrue(vm.isGroupExcludedFromAutoFill(groupID: child.id))
        XCTAssertFalse(
            vm.isGroupExclusionInherited(groupID: parent.id),
            "The parent carries the flag itself"
        )
        XCTAssertTrue(
            vm.isGroupExclusionInherited(groupID: child.id),
            "The child is only excluded through its parent"
        )
        XCTAssertFalse(vm.isGroupExcludedFromAutoFill(groupID: rootGroupID))
    }

    func testSettingGroupIconAppliesToTheGroup() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Banking", in: rootGroupID)
        let group = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Banking" }))
        XCTAssertNotEqual(group.iconID, 37)

        try vm.setGroupIcon(37, groupID: group.id)

        XCTAssertEqual(vm.group(withID: group.id)?.iconID, 37)
        XCTAssertTrue(vm.isDirty)
    }

    /// KDBX writes `<IconID>` as a bare integer, so an index with no glyph would be
    /// persisted and then render as whatever fallback each client happens to pick.
    func testSettingGroupIconIgnoresIndexesOutsideTheStandardSet() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Unchanged", in: rootGroupID)
        let group = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Unchanged" }))
        let originalIconID = group.iconID

        try vm.setGroupIcon(69, groupID: group.id)
        try vm.setGroupIcon(-1, groupID: group.id)
        try vm.setGroupIcon(Int.max, groupID: group.id)

        XCTAssertEqual(vm.group(withID: group.id)?.iconID, originalIconID)
    }

    /// Re-picking the icon a group already has would otherwise cost a full re-encrypt
    /// and save for no visible change.
    func testSettingGroupIconToTheCurrentIconIsANoOp() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Same Icon", in: rootGroupID)
        let group = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Same Icon" }))
        let modificationTimeBefore = group.lastModificationTime

        try vm.setGroupIcon(group.iconID, groupID: group.id)

        XCTAssertEqual(vm.group(withID: group.id)?.lastModificationTime, modificationTimeBefore)
    }

    func testSettingEntryIconAppliesToTheEntry() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first)
        XCTAssertNotEqual(entry.iconID, 37)

        try vm.setEntryIcon(.standard(iconID: 37), entryID: entry.id)

        XCTAssertEqual(vm.entry(withID: entry.id)?.iconID, 37)
        XCTAssertTrue(vm.isDirty)
    }

    /// Same reason `setGroupIcon` screens the index: KDBX writes `<IconID>` as a
    /// bare integer, so an index with no glyph is persisted happily and then
    /// rendered as whatever fallback each client picks.
    func testSettingEntryIconIgnoresIndexesOutsideTheStandardSet() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first)
        let originalIconID = entry.iconID

        try vm.setEntryIcon(.standard(iconID: 69), entryID: entry.id)
        try vm.setEntryIcon(.standard(iconID: -1), entryID: entry.id)
        try vm.setEntryIcon(.standard(iconID: Int.max), entryID: entry.id)

        XCTAssertEqual(vm.entry(withID: entry.id)?.iconID, originalIconID)
        XCTAssertFalse(vm.isDirty)
    }

    /// A `<CustomIconUUID>` that resolves to nothing renders as each client's own
    /// fallback, which is a worse outcome than leaving the icon the entry has.
    func testSettingEntryIconIgnoresACustomIconTheDatabaseDoesNotDefine() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first)

        try vm.setEntryIcon(.custom(uuid: UUID()), entryID: entry.id)

        XCTAssertNil(vm.entry(withID: entry.id)?.customIconUUID)
        XCTAssertFalse(vm.isDirty)
    }

    /// Re-picking the icon an entry already shows would otherwise cost a full
    /// re-encrypt, a save, and a history version for no visible change.
    func testSettingEntryIconToTheCurrentIconIsANoOp() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first)
        let historyCountBefore = entry.history.count

        try vm.setEntryIcon(.standard(iconID: entry.iconID), entryID: entry.id)

        XCTAssertEqual(vm.entry(withID: entry.id)?.history.count, historyCountBefore)
        XCTAssertFalse(vm.isDirty)
    }

    /// The picker asks before it offers the action, so the answer has to match
    /// what `downloadFavicon` would actually do — a button that is enabled and
    /// then refuses is worse than one that was never offered.
    func testFaviconDownloadIsOfferedOnlyForAPublicWebsiteAddress() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        func entryID(url: String, title: String) throws -> UUID {
            try vm.applyEntryEdit(
                .createEntry(parentGroupID: rootGroupID, draft: EntryDraftPayload(title: title, url: url))
            )
            return try XCTUnwrap(vm.visibleRootGroup?.allEntries.first { $0.title == title }?.id)
        }

        let publicSite = try entryID(url: "https://example.com/login", title: "Public")
        XCTAssertTrue(vm.canDownloadFavicon(forEntryID: publicSite))

        for (url, title) in [
            ("", "No URL"),
            ("http://localhost:8080", "Localhost"),
            ("https://192.168.1.10", "Private IP"),
            ("https://nas.local", "Private TLD"),
        ] {
            let id = try entryID(url: url, title: title)
            XCTAssertFalse(
                vm.canDownloadFavicon(forEntryID: id),
                "\(title) names no host a favicon service could be asked about"
            )
            do {
                try await vm.downloadFavicon(forEntryID: id)
                XCTFail("\(title) must fail before any network call")
            } catch {
                XCTAssertEqual(error as? DatabaseViewModel.FaviconDownloadFailure, .noPublicDomain)
            }
        }
    }

    /// `unlockedMeta` is only refreshed by a successful save, so every
    /// custom-icon read has to go through the draft as well. Otherwise a save
    /// that fails — offline, conflicted — leaves the entry pointing at a UUID
    /// nothing can resolve: it renders its fallback icon and the picker omits
    /// the image, so a download that worked looks like one that did nothing.
    /// A retry then misses the no-op guard and writes another history version.
    func testACustomIconIsVisibleBeforeTheSaveThatWouldPersistIt() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first)
        let iconUUID = UUID()
        let imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x11, 0x22])

        try vm.applyEntryEdit(
            .addEntryCustomIcon(entryID: entry.id, iconUUID: iconUUID, imageData: imageData)
        )

        let updated = try XCTUnwrap(vm.entry(withID: entry.id))
        XCTAssertEqual(updated.customIconUUID, iconUUID)
        XCTAssertEqual(
            vm.customIconData(for: updated), imageData,
            "the entry must render the icon it was just given, saved or not"
        )
        XCTAssertTrue(
            vm.customIcons.contains { $0.id == iconUUID && $0.data == imageData },
            "and the picker must offer it"
        )
    }

    /// Nothing was saved, so the icon is still only in the draft — and the
    /// picker offering it has to mean picking it works.
    func testAnUnsavedCustomIconCanBeSelectedForAnotherEntry() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entries = try XCTUnwrap(vm.visibleRootGroup?.allEntries)
        let first = try XCTUnwrap(entries.first)
        let second = try XCTUnwrap(entries.dropFirst().first)
        let iconUUID = UUID()

        try vm.applyEntryEdit(
            .addEntryCustomIcon(entryID: first.id, iconUUID: iconUUID, imageData: Data([0x01, 0x02]))
        )
        try vm.setEntryIcon(.custom(uuid: iconUUID), entryID: second.id)

        XCTAssertEqual(vm.entry(withID: second.id)?.customIconUUID, iconUUID)
    }

    /// The picker reads a clean return as success: it dismisses and runs the
    /// follow-up save with nothing staged, which is indistinguishable from a
    /// stored icon. The window is narrow — a tap racing a read-only flip from
    /// another scene — but a distinct error costs nothing.
    func testDownloadingAFaviconIntoAReadOnlyDatabaseFails() async throws {
        var reference = try makeReference()
        reference.isReadOnly = true
        DatabaseListStore.testUpsert(reference)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)
        XCTAssertTrue(vm.isReadOnly)

        let entryID = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first { $0.url.isEmpty == false }?.id)
        XCTAssertFalse(vm.canDownloadFavicon(forEntryID: entryID))

        do {
            try await vm.downloadFavicon(forEntryID: entryID)
            XCTFail("a read-only database must refuse the edit rather than return cleanly")
        } catch {
            XCTAssertEqual(error as? DatabaseViewModel.FaviconDownloadFailure, .entryNotEditable)
        }
    }

    func testDownloadingAFaviconForAnEntryThatIsGoneFails() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        do {
            try await vm.downloadFavicon(forEntryID: UUID())
            XCTFail("an entry that no longer exists must not read as a stored icon")
        } catch {
            XCTAssertEqual(error as? DatabaseViewModel.FaviconDownloadFailure, .entryNotEditable)
        }
    }

    /// `applyEntryEdit` has no reentry guard, so an edit can land while a save's
    /// upload is in flight — and that edit's own follow-up save no-ops on
    /// `isSaving`. The in-flight save must go around again for it: clearing the
    /// draft unconditionally on completion silently threw the edit away, with
    /// nothing left dirty to ever save it.
    func testAnEditAppliedWhileASaveIsInFlightIsSavedNotDiscarded() async throws {
        let gate = InFlightSaveGate()
        let recorder = SavedDraftRecorder()

        let vm = DatabaseViewModel(
            databaseReference: try makeReference(),
            localSaveOperation: { draft, _, _, _, _, _, _ in
                await recorder.record(editCount: draft.pendingEdits.count)
                await gate.parkFirstCall()
                return .saved(newSHA512: Data("saved-\(draft.pendingEdits.count)".utf8))
            }
        )
        await vm.unlock(password: fixturePassword)

        let entries = try XCTUnwrap(vm.visibleRootGroup?.allEntries)
        let first = try XCTUnwrap(entries.first)
        let second = try XCTUnwrap(entries.dropFirst().first)

        try vm.applyEntryEdit(.setEntryIcon(entryID: first.id, icon: .standard(iconID: 5)))
        let saveTask = Task { try await vm.save() }
        do {
            try await gate.firstCallStarted(for: saveTask)

            // The mid-save edit, exactly as a view would produce it: apply, then a
            // follow-up save that no-ops against the in-flight one.
            try vm.applyEntryEdit(.setEntryIcon(entryID: second.id, icon: .standard(iconID: 7)))
            await vm.saveHandlingError()
            XCTAssertTrue(vm.isDirty, "the mid-save edit must still be pending while the first upload runs")

            await gate.releaseFirstCall()
            try await saveTask.value

            let editCounts = await recorder.editCounts
            XCTAssertEqual(editCounts, [1, 2], "the save must go around again, writing the grown draft whole")
            XCTAssertFalse(vm.isDirty, "nothing may be left behind once both uploads landed")
            XCTAssertNil(vm.saveError)
            XCTAssertEqual(vm.entry(withID: first.id)?.iconID, 5)
            XCTAssertEqual(vm.entry(withID: second.id)?.iconID, 7)
        } catch {
            await gate.releaseFirstCall()
            _ = await saveTask.result
            throw error
        }
    }

    private func makeViewModelWithEditedEntry() async throws -> (
        vm: DatabaseViewModel, entryID: UUID, originalUsername: String, historyCountBefore: Int
    ) {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let original = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first { !$0.username.isEmpty })
        let historyCountBefore = original.history.count
        try vm.applyEntryEdit(
            .updateEntry(
                entryID: original.id,
                draft: EntryDraftPayload(
                    title: original.title,
                    username: "history-updated-user",
                    password: "history-updated-password",
                    url: original.url,
                    notes: original.notes,
                    customFields: original.customFields,
                    tags: original.tags
                )
            )
        )

        return (vm, original.id, original.username, historyCountBefore)
    }

    /// Locking must take the history with it. The viewer can still be on screen when
    /// the app locks, and stored versions are database contents like any other — an
    /// entry's old passwords must not survive the session key being discarded.
    func testHistoryIsUnreachableAfterLocking() async throws {
        let (vm, entryID, _, _) = try await makeViewModelWithEditedEntry()
        XCTAssertFalse(vm.history(forEntryID: entryID).isEmpty, "precondition: versions exist while unlocked")

        vm.lock(manuallyTriggered: true)

        XCTAssertTrue(vm.history(forEntryID: entryID).isEmpty)
        XCTAssertNil(vm.entry(withID: entryID))
        XCTAssertNil(vm.sessionKey)
    }

    func testHistoryExposesTheEntrysEarlierVersions() async throws {
        let (vm, entryID, originalUsername, countBefore) = try await makeViewModelWithEditedEntry()

        let versions = vm.history(forEntryID: entryID)

        XCTAssertEqual(versions.count, countBefore + 1, "the edit adds exactly one version")
        XCTAssertEqual(versions[0].entry.username, originalUsername, "the newest version holds the replaced contents")
        XCTAssertEqual(vm.entry(withID: entryID)?.username, "history-updated-user")
    }

    /// KeePass and KeePassXC store history oldest-first, so trusting storage order would put
    /// the oldest version at the top for every database this app did not write. The storage
    /// index must survive the sort, since restoring addresses the raw array.
    func testHistoryIsSortedNewestFirstAndKeepsStorageIndices() async throws {
        let (vm, entryID, _, _) = try await makeViewModelWithEditedEntry()

        let versions = vm.history(forEntryID: entryID)
        let times = versions.compactMap(\.entry.lastModificationTime)

        XCTAssertEqual(times, times.sorted(by: >))
        XCTAssertEqual(Set(versions.map(\.index)), Set(0..<versions.count))
    }

    func testHistoryIsEmptyForAnUnknownEntry() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        XCTAssertTrue(vm.history(forEntryID: UUID()).isEmpty)
    }

    /// A restored password must reach AutoFill. Otherwise someone deliberately rolls back a
    /// password and AutoFill keeps filling the newer one they just discarded — the failure
    /// would be invisible in the app and only show up on a website.
    func testRestoringAnEarlierVersionRepublishesItToTheCredentialStore() async throws {
        let vm = try makeViewModel()
        var observedEntries: [[KPEntry]] = []
        let refreshExpectation = expectation(description: "Credential store refreshed after a restore")

        CredentialIdentityStoreManager.populateObserver = { _, entries in
            observedEntries.append(entries)
            if observedEntries.count == 3 {
                refreshExpectation.fulfill()
            }
        }
        defer { CredentialIdentityStoreManager.populateObserver = nil }

        await vm.unlock(password: fixturePassword)

        let original = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first { !$0.username.isEmpty })
        let originalUsername = original.username
        try vm.applyEntryEdit(
            .updateEntry(
                entryID: original.id,
                draft: EntryDraftPayload(
                    title: original.title,
                    username: "autofill-updated-user",
                    password: "autofill-updated-password",
                    url: original.url,
                    notes: original.notes,
                    customFields: original.customFields,
                    tags: original.tags
                )
            )
        )

        try vm.restoreEntryVersion(entryID: original.id, historyIndex: 0)

        await fulfillment(of: [refreshExpectation], timeout: 30)

        let republished = try XCTUnwrap(observedEntries.last)
        let entry = try XCTUnwrap(republished.first { $0.id == original.id })
        XCTAssertEqual(
            entry.username,
            originalUsername,
            "AutoFill must see the restored values, not the ones that were rolled back"
        )
    }

    /// Restoring must carry the secondary secrets, not just the password: a version with a
    /// TOTP config and a passkey has to come back usable, both being advertised features.
    func testRestoringCarriesTOTPAndPasskeyBack() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let sessionKey = try XCTUnwrap(vm.sessionKey)

        let original = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first { $0.totpConfig != nil })
        let originalSecret = try XCTUnwrap(original.totpConfig?.secret.decrypt(using: sessionKey))
        let originalPasskey = original.passkeyCredential != nil

        // Edit it in a way that drops the TOTP, then roll that back.
        try vm.applyEntryEdit(
            .updateEntry(
                entryID: original.id,
                draft: EntryDraftPayload(
                    title: original.title,
                    username: original.username,
                    password: "totp-dropped",
                    url: original.url,
                    notes: original.notes,
                    customFields: [:],
                    tags: original.tags,
                    totpConfig: nil
                )
            )
        )
        XCTAssertNil(vm.entry(withID: original.id)?.totpConfig, "precondition: the edit dropped it")

        try vm.restoreEntryVersion(entryID: original.id, historyIndex: 0)

        let restored = try XCTUnwrap(vm.entry(withID: original.id))
        let restoredSecret = try XCTUnwrap(restored.totpConfig?.secret.decrypt(using: sessionKey))
        XCTAssertEqual(restoredSecret, originalSecret, "the TOTP secret must come back intact")
        XCTAssertEqual(restored.hasPasskey, originalPasskey, "a passkey must survive the round trip")
        let code = TOTPGenerator.generateCode(config: try XCTUnwrap(restored.totpConfig), sessionKey: sessionKey)
        XCTAssertFalse(code.isEmpty, "the restored TOTP config must still produce a code")
    }

    /// The Restore action is hidden in a read-only database, but the guard that actually
    /// protects the file is the save path. This pins that a restore cannot slip past it.
    func testRestoringInAReadOnlyDatabaseNeverReachesDisk() async throws {
        var reference = try makeReference()
        reference.isReadOnly = true
        DatabaseListStore.testUpsert(reference)

        let localSaverCalls = CallTracker()
        let vm = DatabaseViewModel(
            databaseReference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        XCTAssertTrue(vm.isReadOnly)

        let entry = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first { !$0.history.isEmpty })
        try vm.restoreEntryVersion(entryID: entry.id, historyIndex: 0)

        do {
            try await vm.save()
            XCTFail("Expected the save to be refused for a read-only database.")
        } catch let error as SaveError {
            XCTAssertEqual(error, .databaseIsReadOnly)
        }

        XCTAssertFalse(localSaverCalls.didCall, "nothing may be written")
    }

    /// The confirmation is usually read with nothing staged — straight after an unlock or
    /// a save — and must not report the history as capped just because no draft exists yet.
    func testRestoreKeepsReplacedStateIsReportedWithoutPendingEdits() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(vm.visibleRootGroup?.allEntries.first { !$0.history.isEmpty })
        XCTAssertNil(vm.draft, "precondition: nothing is staged after a fresh unlock")

        XCTAssertTrue(vm.restoreKeepsReplacedState(entryID: entry.id))

        XCTAssertNil(vm.draft, "asking must not stage a draft")
        XCTAssertFalse(vm.isDirty)
        XCTAssertFalse(vm.restoreKeepsReplacedState(entryID: UUID()), "an unknown entry keeps nothing")
    }

    func testRestoringAnEarlierVersionBringsBackItsValues() async throws {
        let (vm, entryID, originalUsername, _) = try await makeViewModelWithEditedEntry()

        try vm.restoreEntryVersion(entryID: entryID, historyIndex: 0)

        XCTAssertEqual(vm.entry(withID: entryID)?.username, originalUsername)
        XCTAssertTrue(vm.isDirty)
    }

    /// Restoring must stay undoable: the replaced state becomes the newest version.
    func testRestoringKeepsTheReplacedStateSoItCanBeUndone() async throws {
        let (vm, entryID, originalUsername, _) = try await makeViewModelWithEditedEntry()

        try vm.restoreEntryVersion(entryID: entryID, historyIndex: 0)
        XCTAssertEqual(vm.history(forEntryID: entryID).first?.entry.username, "history-updated-user")

        try vm.restoreEntryVersion(entryID: entryID, historyIndex: 0)

        XCTAssertEqual(vm.entry(withID: entryID)?.username, "history-updated-user")
        XCTAssertEqual(vm.history(forEntryID: entryID).first?.entry.username, originalUsername)
    }

    func testRestoringAnOutOfRangeVersionThrowsAndChangesNothing() async throws {
        let (vm, entryID, _, _) = try await makeViewModelWithEditedEntry()
        let usernameBefore = vm.entry(withID: entryID)?.username

        XCTAssertThrowsError(try vm.restoreEntryVersion(entryID: entryID, historyIndex: 5))

        XCTAssertEqual(vm.entry(withID: entryID)?.username, usernameBefore)
    }

    func testShowingGroupInAutoFillAgainOverridesExcludedParent() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Excluded Parent", in: rootGroupID)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Excluded Parent" }))
        try vm.createGroup(named: "Exception", in: parent.id)
        let child = try XCTUnwrap(vm.group(withID: parent.id)?.groups.first)

        try vm.setGroupExcludedFromAutoFill(true, groupID: parent.id)
        try vm.setGroupExcludedFromAutoFill(false, groupID: child.id)

        XCTAssertTrue(vm.isGroupExcludedFromAutoFill(groupID: parent.id))
        XCTAssertFalse(vm.isGroupExcludedFromAutoFill(groupID: child.id))
    }

    func testSearchMatchesAdditionalURLFields() async throws {
        let entry = KPEntry(
            title: "Router",
            url: "https://admin.example.com",
            customFields: ["KP2A_URL_1": "https://portal.example.net"]
        )
        let vm = try await makeInjectedViewModel(rootGroup: KPGroup(name: "Root", entries: [entry]))

        vm.searchText = "portal.example"

        XCTAssertEqual(vm.searchResults.map(\.id), [entry.id])
    }

    func testSearchProtectedFieldsSwitchDecidesWhetherSearchMatchesProtectedStandardFields() async throws {
        let entry = KPEntry(title: "Bank", username: "alice", url: "https://secret.example", notes: "vault note",
                            protectedStringKeys: ["UserName", "URL", "Notes"])
        let vm = try await makeInjectedViewModel(rootGroup: KPGroup(name: "Root", entries: [entry]))
        vm.searchesProtectedFields = true

        for query in ["alice", "secret.example", "vault note"] {
            vm.searchText = query
            XCTAssertEqual(vm.searchResults.map(\.id), [entry.id], "\(query): matched by default")
        }

        vm.searchText = "alice"
        vm.searchesProtectedFields = false
        XCTAssertEqual(vm.searchResults, [], "Turning the switch off refreshes the open search")
        for query in ["secret.example", "vault note"] {
            XCTAssertEqual(vm.entries(matching: query), [], "\(query): not searched when switched off")
        }
        XCTAssertEqual(vm.entries(matching: "bank").map(\.id), [entry.id], "The title is always searched")

        let picker = AutoFillSearchResults(entries: [], searchIndex: EntrySearchIndex(entries: [entry]),
                                           possibleEntries: [], query: "alice", hasExpandedSearch: true)
        XCTAssertEqual(picker.entries.map(\.id), [entry.id], "The AutoFill picker always searches protected fields")

        vm.searchesProtectedFields = true
        XCTAssertEqual(vm.searchResults.map(\.id), [entry.id])
    }

    func testSearchResultsFollowTheSortOrderAndResortWhenItChanges() async throws {
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "B", entries: [KPEntry(title: "Shared Zulu")]),
            KPGroup(name: "A", entries: [KPEntry(title: "Shared Alpha"), KPEntry(title: "Shared Mike")]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        vm.sortOrder = .title
        vm.sortAscending = true

        vm.searchText = "Shared"
        XCTAssertEqual(vm.searchResults.map(\.title), ["Shared Alpha", "Shared Mike", "Shared Zulu"])

        vm.sortAscending = false
        XCTAssertEqual(vm.searchResults.map(\.title), ["Shared Zulu", "Shared Mike", "Shared Alpha"])
        vm.sortAscending = true
    }

    func testEntriesInGroupHiddenFromSearchAreExcludedFromSearchResults() async throws {
        let visible = KPEntry(title: "Searchable Alpha")
        let hidden = KPEntry(title: "Searchable Beta")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [visible]),
            KPGroup(name: "Secret", entries: [hidden], searchingEnabled: .disabled),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        vm.searchText = "Searchable"

        XCTAssertEqual(vm.searchResults.map(\.id), [visible.id])
        XCTAssertFalse(
            vm.isEntryInRecycleBin(entryID: hidden.id),
            "Search exclusion must not mark entries as recycled"
        )
    }

    /// The model seam behind deleting from the search results (#118): the
    /// deletion is keyed by entry ID, so it does not depend on which list
    /// raised it, and the results drop the entry because the recycle bin is
    /// excluded from the search index.
    func testDeletingAnEntryWhileSearchingRecyclesItAndDropsItFromResults() async throws {
        let target = KPEntry(title: "Searchable Alpha")
        let sibling = KPEntry(title: "Searchable Beta")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target, sibling]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        vm.searchText = "Searchable"
        XCTAssertEqual(Set(vm.searchResults.map(\.id)), [target.id, sibling.id])
        let revisionBeforeDelete = vm.contentRevision

        try vm.deleteEntry(target.id, sendToRecycleBin: true)

        XCTAssertGreaterThan(vm.contentRevision, revisionBeforeDelete)
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: target.id))
        XCTAssertEqual(vm.searchResults.map(\.id), [sibling.id])
    }

    /// Search never surfaces recycled entries, so a deletion raised from the
    /// results is always the soft one — the permanent variant stays reachable
    /// only from inside the bin.
    func testRecycledEntriesStayOutOfSearchResults() async throws {
        let target = KPEntry(title: "Searchable Alpha")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        vm.searchText = "Searchable"
        XCTAssertEqual(vm.searchResults.map(\.id), [target.id])

        try vm.deleteEntry(target.id, sendToRecycleBin: true)

        XCTAssertTrue(vm.searchResults.isEmpty)
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: target.id))
    }

    // MARK: - Query search and reveal (macOS menu bar quick search, #156)

    /// The quick search uses the main search's matching rules on a query of
    /// its own, so typing in the menu bar panel never moves the window's
    /// search field or its results.
    func testEntriesMatchingAQueryFollowTheSearchRulesWithoutTouchingTheSearchField() async throws {
        let visible = KPEntry(title: "Searchable Alpha")
        let hidden = KPEntry(title: "Searchable Beta")
        let other = KPEntry(title: "Something Else")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [visible, other]),
            KPGroup(name: "Secret", entries: [hidden], searchingEnabled: .disabled),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.entries(matching: "  searchable ").map(\.id), [visible.id])
        XCTAssertTrue(vm.entries(matching: "   ").isEmpty)
        XCTAssertEqual(vm.searchText, "")
        XCTAssertTrue(vm.searchResults.isEmpty)
    }

    func testEntriesMatchingAQueryAreEmptyOnceLocked() async throws {
        let target = KPEntry(title: "Searchable Alpha")
        let vm = try await makeInjectedViewModel(rootGroup: KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target]),
        ]))
        XCTAssertFalse(vm.entries(matching: "Searchable").isEmpty)

        vm.lockRequest(force: true)

        XCTAssertTrue(vm.entries(matching: "Searchable").isEmpty)
    }

    func testRevealEntrySelectsItInsideItsOwnGroup() async throws {
        let target = KPEntry(title: "Nested Target")
        let nested = KPGroup(name: "Nested", entries: [target])
        let vm = try await makeInjectedViewModel(rootGroup: KPGroup(name: "Root", groups: [
            KPGroup(name: "Parent", groups: [nested]),
        ]))
        vm.searchText = "Nested"

        vm.revealEntry(target.id)

        XCTAssertEqual(vm.workspace.selectedGroupID, nested.id)
        XCTAssertEqual(vm.workspace.selectedEntryID, target.id)
        XCTAssertNil(vm.workspace.selectedTag)
        XCTAssertEqual(vm.searchText, "Nested", "Clearing the query would make the workspace drop the selection")
    }

    func testRevealEntryIgnoresUnknownEntriesAndLockedSessions() async throws {
        let target = KPEntry(title: "Target")
        let vm = try await makeInjectedViewModel(rootGroup: KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target]),
        ]))
        let groupBefore = vm.workspace.selectedGroupID

        vm.revealEntry(UUID())
        XCTAssertEqual(vm.workspace.selectedGroupID, groupBefore)
        XCTAssertNil(vm.workspace.selectedEntryID)

        vm.lockRequest(force: true)
        vm.revealEntry(target.id)
        XCTAssertNil(vm.workspace.selectedEntryID)
    }

    func testRevealEntryLeavesASelectedCollectionForTheEntrysGroup() async throws {
        let target = KPEntry(title: "Target")
        let work = KPGroup(name: "Work", entries: [target])
        let vm = try await makeInjectedViewModel(rootGroup: KPGroup(name: "Root", groups: [work]))
        vm.workspace.selectedCollection = .allEntries

        vm.revealEntry(target.id)

        XCTAssertNil(vm.workspace.selectedCollection)
        XCTAssertEqual(vm.workspace.selectedGroupID, work.id)
        XCTAssertEqual(vm.workspace.selectedEntryID, target.id)
    }

    func testSelectedCollectionSurvivesEditsAndClearsOnLock() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Collection Selection")
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)
        vm.workspace.selectedCollection = .verificationCodes
        XCTAssertNil(vm.workspace.selectedGroupID)

        try vm.applyEntryEdit(.createEntry(parentGroupID: rootID, draft: EntryDraftPayload(title: "Unrelated")))

        XCTAssertEqual(vm.workspace.selectedCollection, .verificationCodes)
        XCTAssertNil(vm.workspace.selectedGroupID, "The root fallback must not replace a selected collection")

        vm.lock()
        XCTAssertNil(vm.workspace.selectedCollection)
    }

    #if os(macOS)
    func testEntriesForASidebarSelectionUseTheCollectionGroupOrTag() async throws {
        let totpConfig = TOTPConfig(secret: EncryptedValue(sealedData: Data([0]), hasValue: true))
        let recycleBin = KPGroup(
            name: "Recycle Bin",
            entries: [KPEntry(title: "Recycled Code", tags: ["Work"], totpConfig: totpConfig)]
        )
        let work = KPGroup(name: "Work", entries: [
            KPEntry(title: "Zulu Code", tags: ["Work"], totpConfig: totpConfig),
            KPEntry(title: "Alpha Plain"),
        ])
        let root = KPGroup(
            name: "Root",
            entries: [KPEntry(title: "Mike Root", tags: ["Work"])],
            groups: [work, recycleBin],
            recycleBinUUID: recycleBin.id
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        let all = vm.entries(for: .collection(.allEntries))
        XCTAssertEqual(Set(all.map(\.title)), ["Zulu Code", "Alpha Plain", "Mike Root"])
        XCTAssertEqual(all.map(\.id), vm.sortedEntries(vm.allEntries).map(\.id), "Collections follow the sort order")
        XCTAssertEqual(vm.entries(for: .collection(.verificationCodes)).map(\.title), ["Zulu Code"])
        XCTAssertTrue(vm.entries(for: .collection(.tags)).isEmpty)
        XCTAssertTrue(vm.entries(for: .collection(.recycleBin)).isEmpty)
        XCTAssertEqual(vm.entries(for: .group(work.id)).map(\.id), vm.sortedEntries(work.entries).map(\.id))
        XCTAssertTrue(vm.entries(for: .group(UUID())).isEmpty)
        XCTAssertEqual(Set(vm.entries(for: .tag("Work")).map(\.title)), ["Zulu Code", "Mike Root"])
    }

    func testSidebarSelectionMirrorsTheWorkspace() {
        let workspace = DatabaseWorkspaceState()
        XCTAssertNil(MacSidebarSelection(workspace: workspace))
        let groupID = UUID()
        for selection: MacSidebarSelection in [.group(groupID), .tag("Work"), .collection(.allEntries), .group(groupID)] {
            selection.apply(to: workspace)
            XCTAssertEqual(MacSidebarSelection(workspace: workspace), selection)
        }
        XCTAssertNil(workspace.selectedCollection)
        XCTAssertNil(workspace.selectedTag)
    }
    #endif

    // MARK: - Entry row Move to Group gate (#134)

    /// `EntryRowActions.canMove` is the one gate every entry row's Move
    /// to Group item — and, through it, Duplicate and Select — reads, so each condition
    /// is pinned here rather than per shell.
    func testEntryRowMoveIsOfferedForAWritableEntryOutsideTheRecycleBin() async throws {
        let target = KPEntry(title: "Movable")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertTrue(EntryRowActions(entryID: target.id, session: vm).canMove)
    }

    func testEntryRowMoveIsWithheldForARecycledEntry() async throws {
        let target = KPEntry(title: "Recycled")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        try vm.deleteEntry(target.id, sendToRecycleBin: true)

        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: target.id))
        XCTAssertFalse(EntryRowActions(entryID: target.id, session: vm).canMove)
    }

    func testEntryRowMoveIsWithheldInAReadOnlyDatabase() async throws {
        let target = KPEntry(title: "Frozen")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        DatabaseListStore.testUpsert(vm.databaseReference)

        vm.setReadOnly(true)

        XCTAssertTrue(vm.isReadOnly)
        XCTAssertFalse(EntryRowActions(entryID: target.id, session: vm).canMove)
    }

    func testAnEntryInAGroupInsideTheRecycleBinIsDeletedPermanently() async throws {
        let nested = KPEntry(title: "Nested")
        let bin = KPGroup(name: "Recycle Bin", groups: [KPGroup(name: "Old Group", entries: [nested])])
        let root = KPGroup(name: "Root", groups: [KPGroup(name: "Visible"), bin], recycleBinUUID: bin.id)
        let vm = try await makeInjectedViewModel(rootGroup: root)

        let actions = EntryRowActions(entryID: nested.id, session: vm)
        XCTAssertTrue(actions.deletesPermanently)
        XCTAssertEqual(actions.deleteTitle, String(localized: "Delete Permanently"))
        XCTAssertEqual(actions.deleteAccessibilityIdentifier, "entry-row.delete-permanent")
        guard case .entry(let deletion) = actions.pendingDeletion else { return XCTFail("Expected an entry deletion") }
        XCTAssertFalse(deletion.sendToRecycleBin)
        XCTAssertFalse(actions.canSelect)
    }

    func testEntryRowActionsGateCopyDuplicateRestoreAndDeletePerEntry() async throws {
        let target = KPEntry(title: "Target", username: "user", password: .empty)
        let empty = KPEntry(title: "Empty")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [target, empty]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        let live = EntryRowActions(entryID: target.id, session: vm)
        XCTAssertTrue(live.canCopyUsername)
        XCTAssertFalse(live.canCopyPassword, "no password to copy")
        XCTAssertTrue(live.canDuplicate)
        XCTAssertTrue(live.canSelect)
        XCTAssertFalse(live.canRestore)
        XCTAssertTrue(live.canDelete)
        XCTAssertEqual(live.deleteTitle, String(localized: "Delete"))
        XCTAssertEqual(live.deleteAccessibilityIdentifier, "entry-row.delete-context")
        guard case .entry(let deletion) = live.pendingDeletion else { return XCTFail("Expected an entry deletion") }
        XCTAssertEqual(deletion.entryID, target.id)
        XCTAssertTrue(deletion.sendToRecycleBin)
        XCTAssertFalse(EntryRowActions(entryID: empty.id, session: vm).canCopyUsername)
        let editor = try XCTUnwrap(live.makeDuplicateEditor())
        XCTAssertEqual(editor.username, "user")

        var withPassword = target
        withPassword.password = try EncryptedValue.encrypt("secret", using: try XCTUnwrap(vm.sessionKey))
        XCTAssertTrue(EntryRowActions(entry: withPassword, session: vm).canCopyPassword,
                      "a row's own entry value drives the copy gates")

        var copied: [String] = []
        live.copyUsername(using: EntrySecretAction()) { copied.append($0) }
        XCTAssertEqual(copied, ["user"])

        try vm.deleteEntry(target.id, sendToRecycleBin: true)
        let recycled = EntryRowActions(entryID: target.id, session: vm)
        XCTAssertFalse(recycled.canDuplicate)
        XCTAssertFalse(recycled.canSelect)
        XCTAssertTrue(recycled.canRestore)
        XCTAssertTrue(recycled.canDelete)
        XCTAssertEqual(recycled.deleteTitle, String(localized: "Delete Permanently"))
        XCTAssertEqual(recycled.deleteAccessibilityIdentifier, "entry-row.delete-permanent")
        guard case .entry(let permanent) = recycled.pendingDeletion else { return XCTFail("Expected an entry deletion") }
        XCTAssertFalse(permanent.sendToRecycleBin)

        vm.lock()
        XCTAssertFalse(EntryRowActions(entryID: empty.id, session: vm).canDuplicate, "duplicating needs the session key")
    }

    func testSearchExclusionIsInheritedBySubgroups() async throws {
        let visible = KPEntry(title: "Searchable Alpha")
        let deeplyHidden = KPEntry(title: "Searchable Deep")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Visible", entries: [visible]),
            KPGroup(
                name: "Secret",
                groups: [KPGroup(name: "Deeper", entries: [deeplyHidden])],
                searchingEnabled: .disabled
            ),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        vm.searchText = "Searchable"

        XCTAssertEqual(vm.searchResults.map(\.id), [visible.id])
    }

    func testExplicitlyEnabledSubgroupOverridesInheritedSearchExclusion() async throws {
        let hidden = KPEntry(title: "Searchable Hidden")
        let reEnabled = KPEntry(title: "Searchable Exception")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(
                name: "Secret",
                entries: [hidden],
                groups: [KPGroup(name: "Exception", entries: [reEnabled], searchingEnabled: .enabled)],
                searchingEnabled: .disabled
            ),
            KPGroup(name: "Filler"),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        vm.searchText = "Searchable"

        XCTAssertEqual(vm.searchResults.map(\.id), [reEnabled.id])
    }

    func testTogglingSearchExclusionUpdatesSearchResultsLive() async throws {
        let target = KPEntry(title: "Toggle Target")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Hideable", entries: [target]),
            KPGroup(name: "Filler"),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        let group = try XCTUnwrap(vm.currentRootGroup?.groups.first(where: { $0.name == "Hideable" }))

        vm.searchText = "Toggle Target"
        XCTAssertEqual(vm.searchResults.map(\.id), [target.id])

        try vm.setGroupExcludedFromAutoFill(true, groupID: group.id)
        XCTAssertTrue(vm.searchResults.isEmpty)

        try vm.setGroupExcludedFromAutoFill(false, groupID: group.id)
        XCTAssertEqual(vm.searchResults.map(\.id), [target.id])
    }

    /// Deliberate: `<EnableSearching>` hides a group from search and AutoFill,
    /// not from browsing surfaces — the tag browser keeps listing its entries.
    func testTagBrowserStillListsEntriesInGroupsHiddenFromSearch() async throws {
        let tagged = KPEntry(title: "Tagged Hidden", tags: ["ops"], hasTagsElement: true)
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Secret", entries: [tagged], searchingEnabled: .disabled),
            KPGroup(name: "Filler"),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.entries(withTag: "ops").map(\.id), [tagged.id])

        vm.searchText = "ops"
        XCTAssertTrue(vm.searchResults.isEmpty)
    }

    func testFolderPathJoinsAncestorGroupNamesBelowVisibleRoot() async throws {
        let nested = KPEntry(title: "Nested")
        let topLevel = KPEntry(title: "Top Level")
        let root = KPGroup(
            name: "Root",
            entries: [topLevel],
            groups: [KPGroup(name: "Work", groups: [KPGroup(name: "Servers", entries: [nested])])]
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.folderPath(forEntryID: nested.id), "Work / Servers")
        XCTAssertNil(vm.folderPath(forEntryID: topLevel.id))
        XCTAssertNil(vm.folderPath(forEntryID: UUID()))
    }

    /// A KDBX tree wraps everything in a synthetic root whose one child is the
    /// visible root; neither name belongs in an entry's folder path.
    func testFolderPathExcludesSyntheticWrapperAndVisibleRootName() async throws {
        let nested = KPEntry(title: "Nested")
        let topLevel = KPEntry(title: "Top Level")
        let wrapper = KPGroup(name: "Wrapper", groups: [
            KPGroup(
                name: "Passwords",
                entries: [topLevel],
                groups: [KPGroup(name: "Work", entries: [nested])]
            ),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: wrapper)

        XCTAssertEqual(vm.folderPath(forEntryID: nested.id), "Work")
        XCTAssertNil(vm.folderPath(forEntryID: topLevel.id))
    }

    /// All Entries is a browsing surface like the tag browser: it keeps the
    /// entries of groups hidden from search, and drops only what is recycled.
    func testAllEntriesListsEveryEntryOutsideTheRecycleBin() async throws {
        let recycleBin = KPGroup(
            name: "Recycle Bin",
            entries: [KPEntry(title: "Recycled")],
            groups: [KPGroup(name: "Old Projects", entries: [KPEntry(title: "Recycled Nested")])]
        )
        let root = KPGroup(
            name: "Root",
            entries: [KPEntry(title: "Top Level")],
            groups: [
                KPGroup(
                    name: "Work",
                    entries: [KPEntry(title: "VPN")],
                    groups: [KPGroup(name: "Tools", entries: [KPEntry(title: "Team Chat")])]
                ),
                KPGroup(name: "Secret", entries: [KPEntry(title: "Hidden")], searchingEnabled: .disabled),
                recycleBin,
            ],
            recycleBinUUID: recycleBin.id
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.allEntries.map(\.title), ["Top Level", "VPN", "Team Chat", "Hidden"])
        XCTAssertEqual(
            vm.allEntriesGroupCount,
            3,
            "Work, Tools and Secret; neither the root nor the recycle bin's groups count"
        )
        XCTAssertEqual(vm.recycleBinGroup?.id, recycleBin.id)
    }

    /// The visible root is where browsing starts, so like the parser's
    /// wrapper above it, it is not one of the groups the entries are spread
    /// over.
    func testAllEntriesGroupCountExcludesSyntheticWrapperAndVisibleRoot() async throws {
        let wrapper = KPGroup(name: "Wrapper", groups: [
            KPGroup(
                name: "Passwords",
                entries: [KPEntry(title: "Top Level")],
                groups: [KPGroup(name: "Work", entries: [KPEntry(title: "Nested")])]
            ),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: wrapper)

        XCTAssertEqual(vm.allEntries.map(\.title), ["Top Level", "Nested"])
        XCTAssertEqual(vm.allEntriesGroupCount, 1)
        XCTAssertNil(vm.recycleBinGroup, "Nothing has been recycled, so there is no bin to open")
    }

    func testAllEntriesFollowsARecycledEntryOutOfTheList() async throws {
        let vm = try await makeCreatedViewModel(displayName: "All Entries Recycle")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.applyEntryEdit(
            .createEntry(parentGroupID: parentGroupID, draft: EntryDraftPayload(title: "Doomed"))
        )
        try vm.applyEntryEdit(
            .createEntry(parentGroupID: parentGroupID, draft: EntryDraftPayload(title: "Survivor"))
        )
        let doomed = try XCTUnwrap(vm.allEntries.first(where: { $0.title == "Doomed" }))
        let groupCountBeforeDelete = vm.allEntriesGroupCount

        try vm.deleteEntry(doomed.id, sendToRecycleBin: true)

        XCTAssertEqual(vm.allEntries.map(\.title), ["Survivor"])
        XCTAssertEqual(vm.recycleBinGroup?.entries.map(\.id), [doomed.id])
        XCTAssertEqual(
            vm.allEntriesGroupCount,
            groupCountBeforeDelete,
            "The bin the delete created is not a browsing group"
        )
    }

    func testVerificationCodeEntriesKeepsOnlyLiveEntriesWithACode() async throws {
        let totpConfig = TOTPConfig(secret: EncryptedValue(sealedData: Data([0]), hasValue: true))
        let recycleBin = KPGroup(
            name: "Recycle Bin",
            entries: [KPEntry(title: "Recycled Code", totpConfig: totpConfig)]
        )
        let root = KPGroup(
            name: "Root",
            entries: [KPEntry(title: "No Code")],
            groups: [
                KPGroup(name: "Work", entries: [
                    KPEntry(title: "Code", totpConfig: totpConfig),
                    KPEntry(title: "Also No Code"),
                ]),
                recycleBin,
            ],
            recycleBinUUID: recycleBin.id
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.verificationCodeEntries.map(\.title), ["Code"])
    }

    func testCollectionCountsLeaveTheRecycleBinOutOfAllEntries() async throws {
        let totpConfig = TOTPConfig(secret: EncryptedValue(sealedData: Data([0]), hasValue: true))
        let recycleBin = KPGroup(
            name: "Recycle Bin",
            entries: [KPEntry(title: "Recycled Code", tags: ["Old"], totpConfig: totpConfig)],
            groups: [KPGroup(name: "Recycled Group")]
        )
        let root = KPGroup(
            name: "Root",
            entries: [KPEntry(title: "Root Entry", tags: ["Home"])],
            groups: [
                KPGroup(name: "Work", entries: [
                    KPEntry(title: "Code", tags: ["Work", "Home"], totpConfig: totpConfig),
                    KPEntry(title: "Plain"),
                ]),
                recycleBin,
            ],
            recycleBinUUID: recycleBin.id
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(
            vm.collectionCounts,
            DatabaseCollectionCounts(allEntries: 3, verificationCodes: 1, tags: 2, recycleBin: 2)
        )
    }

    func testHidingGroupFromAutoFillRemovesItsEntriesFromCredentialStore() async throws {
        let vm = try makeViewModel()
        var observedEntries: [[KPEntry]] = []
        let refreshExpectation = expectation(description: "Credential store refreshed after hiding a group")

        CredentialIdentityStoreManager.populateObserver = { _, entries in
            observedEntries.append(entries)
            if observedEntries.count == 2 {
                refreshExpectation.fulfill()
            }
        }

        await vm.unlock(password: fixturePassword)

        let workGroup = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" }))
        let hiddenEntry = try XCTUnwrap(workGroup.allEntries.first(where: { !$0.title.isEmpty }))
        let hiddenEntryIDs = Set(workGroup.allEntries.map(\.id))

        try vm.setGroupExcludedFromAutoFill(true, groupID: workGroup.id)

        await fulfillment(of: [refreshExpectation], timeout: 30)

        XCTAssertTrue(
            hiddenEntryIDs.isDisjoint(with: Set(observedEntries.last?.map(\.id) ?? [])),
            "Entries of a hidden group must not reach the credential store"
        )

        vm.searchText = hiddenEntry.title
        XCTAssertFalse(
            vm.searchResults.contains(where: { $0.id == hiddenEntry.id }),
            "Hiding a group also hides its entries from the in-app search"
        )
        XCTAssertFalse(
            vm.isEntryInRecycleBin(entryID: hiddenEntry.id),
            "Search exclusion must not mark entries as recycled"
        )
    }

    func testGroupDeletionSummaryCountsEntriesAndNestedGroups() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Parent Summary", in: rootGroupID)
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Parent Summary" }))
        try vm.createGroup(named: "Child Summary", in: parent.id)
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parent.id,
                draft: EntryDraftPayload(title: "Summary Entry", password: "secret")
            )
        )

        let summary = try XCTUnwrap(vm.groupDeletionSummary(forGroupID: parent.id))

        XCTAssertEqual(summary.name, "Parent Summary")
        XCTAssertEqual(summary.entryCount, 1)
        XCTAssertEqual(summary.nestedGroupCount, 1)
        XCTAssertFalse(vm.isGroupProtectedFromDeletion(groupID: parent.id))
    }

    func testMoveToRecycleBinRefreshesCredentialStoreAndRemovesEntry() async throws {
        let vm = try makeViewModel()
        let refreshExpectation = expectation(description: "Credential store refreshed after recycle bin move")
        var observedEntries: [[KPEntry]] = []

        CredentialIdentityStoreManager.populateObserver = { _, entries in
            observedEntries.append(entries)
            if observedEntries.count == 2 {
                refreshExpectation.fulfill()
            }
        }

        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(
            vm.rootGroup?.allEntries.first(where: {
                $0.hasPassword &&
                !$0.url.isEmpty &&
                !$0.username.isEmpty
            })
        )

        try vm.deleteEntry(entry.id, sendToRecycleBin: true)

        await fulfillment(of: [refreshExpectation], timeout: 30)

        XCTAssertFalse(observedEntries.last?.contains(where: { $0.id == entry.id }) ?? true)
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: entry.id))
    }

    func testPermanentDeleteFromRecycleBinRefreshesCredentialStore() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        let entry = try XCTUnwrap(
            vm.rootGroup?.allEntries.first(where: {
                $0.hasPassword &&
                !$0.url.isEmpty &&
                !$0.username.isEmpty
            })
        )

        let recycleExpectation = expectation(description: "Credential store refreshed after recycle bin move")
        var observedRecycleRefresh = false
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            guard observedRecycleRefresh == false else { return }
            observedRecycleRefresh = true
            recycleExpectation.fulfill()
        }
        try vm.deleteEntry(entry.id, sendToRecycleBin: true)
        await fulfillment(of: [recycleExpectation], timeout: 30)
        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: entry.id))

        let refreshExpectation = expectation(description: "Credential store refreshed after permanent delete")
        var refreshedEntries: [KPEntry] = []
        var observedPermanentDeleteRefresh = false
        CredentialIdentityStoreManager.populateObserver = { _, entries in
            guard observedPermanentDeleteRefresh == false else { return }
            observedPermanentDeleteRefresh = true
            refreshedEntries = entries
            refreshExpectation.fulfill()
        }

        try vm.deleteEntry(entry.id, sendToRecycleBin: false)

        await fulfillment(of: [refreshExpectation], timeout: 30)

        XCTAssertFalse(refreshedEntries.contains(where: { $0.id == entry.id }))
        XCTAssertFalse(vm.isEntryInRecycleBin(entryID: entry.id))
    }

    func testCredentialStoreEntriesIncludePasskeyOnlyEntries() {
        let sessionKey = SymmetricKey(size: .bits256)
        let passwordEntry = KPEntry(
            title: "Password Entry",
            username: "alice",
            password: try! EncryptedValue.encrypt("secret", using: sessionKey),
            url: "https://example.com"
        )
        let passkeyEntry = KPEntry(
            title: "Passkey Entry",
            username: "",
            password: .empty,
            url: "https://example.com",
            customFields: passkeyFields(),
            passkeyPrivateKey: try! EncryptedValue.encrypt(
                "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgZz8y\n-----END PRIVATE KEY-----",
                using: sessionKey
            )
        )
        let noteEntry = KPEntry(title: "Note Entry", username: "", password: .empty, url: "")
        let expiredEntry = KPEntry(
            title: "Expired Entry",
            username: "expired",
            password: try! EncryptedValue.encrypt("old-secret", using: sessionKey),
            url: "https://expired.example.com",
            expires: true,
            expiryTime: .distantPast
        )
        let root = KPGroup(
            name: "Root",
            entries: [passwordEntry, passkeyEntry, noteEntry, expiredEntry]
        )

        let identities = DatabaseViewModel.credentialStoreEntries(from: root)

        XCTAssertEqual(Set(identities.map(\.id)), Set([passwordEntry.id, passkeyEntry.id]))
    }

    func testCredentialStoreEntriesSkipsGroupsHiddenFromAutoFill() throws {
        let sessionKey = SymmetricKey(size: .bits256)
        func makeEntry(_ title: String) throws -> KPEntry {
            KPEntry(
                title: title,
                username: "user",
                password: try EncryptedValue.encrypt("secret", using: sessionKey),
                url: "https://example.com"
            )
        }

        let visible = try makeEntry("Visible")
        let hidden = try makeEntry("Hidden")
        let deeplyHidden = try makeEntry("Deeply Hidden")
        let reEnabled = try makeEntry("Re-enabled")

        let root = KPGroup(
            name: "Root",
            entries: [visible],
            groups: [
                KPGroup(
                    name: "Secret",
                    entries: [hidden],
                    groups: [
                        KPGroup(name: "Deeper", entries: [deeplyHidden]),
                        KPGroup(name: "Exception", entries: [reEnabled], searchingEnabled: .enabled),
                    ],
                    searchingEnabled: .disabled
                )
            ]
        )

        let identities = DatabaseViewModel.credentialStoreEntries(from: root)

        XCTAssertEqual(Set(identities.map(\.id)), Set([visible.id, reEnabled.id]))
    }

    func testSaveCoordinatorCredentialStoreEntriesSkipsGroupsHiddenFromAutoFill() throws {
        let sessionKey = SymmetricKey(size: .bits256)
        let visible = KPEntry(
            title: "Visible",
            password: try EncryptedValue.encrypt("secret", using: sessionKey)
        )
        let hidden = KPEntry(
            title: "Hidden",
            password: try EncryptedValue.encrypt("secret", using: sessionKey)
        )
        let root = KPGroup(
            name: "Root",
            entries: [visible],
            groups: [KPGroup(name: "Secret", entries: [hidden], searchingEnabled: .disabled)]
        )

        let entries = AutoFillSaveCoordinator.credentialStoreEntries(from: root)

        XCTAssertEqual(Set(entries.map(\.id)), Set([visible.id]))
    }

    func testUnlockDisabledDatabaseDoesNotPopulateOrClaimActivePointer() async throws {
        let otherReference = try makeReference()
        DatabaseListStore.testUpsert(otherReference)
        DatabaseListStore.markDatabaseOpened(id: otherReference.id)

        let disabledReference = try makeReference(autoFillEnabled: false)
        DatabaseListStore.testUpsert(disabledReference)

        CredentialIdentityStoreManager.populateObserver = { _, _ in
            XCTFail("Unlocking an AutoFill-disabled database must not populate the credential store")
        }

        let vm = try makeViewModel(reference: disabledReference)
        await vm.unlock(password: fixturePassword)

        XCTAssertState(vm.state, is: .unlocked)
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, otherReference.id)
        let storedReference = try XCTUnwrap(
            DatabaseListStore.databases.first(where: { $0.id == disabledReference.id })
        )
        XCTAssertNotNil(storedReference.lastOpenedAt, "markDatabaseOpened still records the open time")
        XCTAssertFalse(storedReference.autoFillEnabled)
    }

    func testUnlockEnabledDatabasePopulatesAndSetsActivePointer() async throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)

        let populateExpectation = expectation(description: "Credential store populated after unlocking an enabled database")
        var observedDatabaseID: UUID?
        var observedEntries: [KPEntry] = []
        var didObservePopulate = false
        CredentialIdentityStoreManager.populateObserver = { databaseID, entries in
            guard didObservePopulate == false else { return }
            didObservePopulate = true
            observedDatabaseID = databaseID
            observedEntries = entries
            populateExpectation.fulfill()
        }

        await vm.unlock(password: fixturePassword)

        await fulfillment(of: [populateExpectation], timeout: 30)
        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(observedDatabaseID, reference.id)
        XCTAssertFalse(observedEntries.isEmpty)
        let unlockedRoot = try XCTUnwrap(vm.rootGroup)
        XCTAssertEqual(
            Set(observedEntries.map(\.id)),
            Set(DatabaseViewModel.credentialStoreEntries(from: unlockedRoot).map(\.id))
        )
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, reference.id)
    }

    func testSaveOnDisabledDatabaseDoesNotRepopulateStore() async throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(
            reference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in
                .saved(newSHA512: Data("saved-hash".utf8))
            }
        )
        await unlockAwaitingInitialPopulate(vm)

        DatabaseListStore.setAutoFillEnabled(false, for: reference)
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            XCTFail("Saving a database disabled for AutoFill must not repopulate the credential store")
        }

        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Saved While Disabled")
        try await vm.save()

        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(vm.draft)
        XCTAssertNil(DatabaseListStore.activeAutoFillDatabaseID)
    }

    func testPopulateCredentialStoreIfUnlockedRereadsFlagFromRegistry() async throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)

        // Disable in the persisted registry only; the view model keeps its
        // (now stale) enabled in-memory copy, so silence proves the guard
        // re-reads the registry.
        DatabaseListStore.setAutoFillEnabled(false, for: reference)
        XCTAssertTrue(vm.databaseReference.autoFillEnabled)
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            XCTFail("The foreground refresh must re-read the persisted AutoFill flag and stay silent")
        }

        vm.populateCredentialStoreIfUnlocked()

        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(DatabaseListStore.activeAutoFillDatabaseID)
    }

    func testUnlockRefreshesOnlyTheUnlockedDatabase() async throws {
        let fake = FakeCredentialIdentityStore()
        let otherDatabaseID = UUID()
        let otherEntry = KPEntry(
            title: "Other Database Entry",
            username: "bob",
            password: try EncryptedValue.encrypt("other-secret", using: SymmetricKey(size: .bits256)),
            url: "https://other-database.example.com"
        )
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: otherEntry, in: otherDatabaseID)
        XCTAssertFalse(fake.stored.isEmpty)
        CredentialIdentityStoreManager.storeProviderOverride = fake

        let mutationExpectation = expectation(description: "Unlock refresh mutated the fake store")
        fake.onMutation = {
            mutationExpectation.fulfill()
        }

        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)

        let populateExpectation = expectation(description: "Populate observer fired for the unlocked database")
        var observedDatabaseIDs: [UUID] = []
        CredentialIdentityStoreManager.populateObserver = { databaseID, _ in
            observedDatabaseIDs.append(databaseID)
            populateExpectation.fulfill()
        }

        await vm.unlock(password: fixturePassword)

        await fulfillment(of: [populateExpectation, mutationExpectation], timeout: 30)
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(observedDatabaseIDs, [reference.id])
        XCTAssertEqual(fake.calls, ["saveCredentialIdentities"])

        let storedDatabaseIDs = Set(fake.stored.compactMap { identity -> UUID? in
            guard let recordIdentifier = identity.recordIdentifier,
                  case .current(let parsed) = CredentialRecordIdentifier.parse(recordIdentifier)
            else { return nil }
            return parsed.databaseID
        })
        XCTAssertEqual(
            storedDatabaseIDs,
            [reference.id, otherDatabaseID],
            "The unlocked database's refresh must keep the other database's identities"
        )
        XCTAssertFalse(fake.calls.contains("replaceCredentialIdentities"))
        XCTAssertFalse(fake.calls.contains("removeAllCredentialIdentities"))
    }

    /// End-to-end version of `testUnlockRefreshesOnlyTheUnlockedDatabase`:
    /// there the first database's identities are hand-seeded, here they are
    /// published by a real unlock. The app holds one session at a time, so
    /// reaching a two-database store means unlock A → lock A → unlock B, and
    /// every step of that sequence has to leave A's suggestions in place for
    /// QuickType to offer both databases for the same site.
    func testUnlockingASecondDatabaseAddsToTheFirstDatabasesIdentities() async throws {
        let fake = FakeCredentialIdentityStore()
        CredentialIdentityStoreManager.storeProviderOverride = fake

        let referenceA = try makeReference()
        DatabaseListStore.testUpsert(referenceA)
        let viewModelA = try makeViewModel(reference: referenceA)
        await unlockAwaitingInitialPopulate(viewModelA)
        try await awaitStoredDatabaseIDs(in: fake, toEqual: [referenceA.id])

        viewModelA.lock(manuallyTriggered: true)
        XCTAssertState(viewModelA.state, is: .locked)

        let referenceB = try makeReference()
        DatabaseListStore.testUpsert(referenceB)
        let viewModelB = try makeViewModel(reference: referenceB)
        await unlockAwaitingInitialPopulate(viewModelB)

        try await awaitStoredDatabaseIDs(in: fake, toEqual: [referenceA.id, referenceB.id])
        XCTAssertFalse(
            fake.calls.contains("removeAllCredentialIdentities"),
            "The second unlock must refresh additively, never empty the store"
        )
    }

    /// Locking is a session teardown, not an AutoFill state change: the
    /// published identities have to survive it, or QuickType suggestions
    /// would vanish the moment the app auto-locks.
    func testLockLeavesPublishedIdentitiesInTheStore() async throws {
        let fake = FakeCredentialIdentityStore()
        CredentialIdentityStoreManager.storeProviderOverride = fake

        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)
        try await awaitStoredDatabaseIDs(in: fake, toEqual: [reference.id])
        let identityCountAfterUnlock = fake.stored.count

        fake.onMutation = { XCTFail("Locking must not mutate the credential identity store") }
        CredentialIdentityStoreManager.clearObserver = {
            XCTFail("Locking must not clear the credential identity store")
        }
        CredentialIdentityStoreManager.removeDatabaseObserver = { _, _ in
            XCTFail("Locking must not remove the database's identities")
        }

        vm.lock(manuallyTriggered: true)

        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertState(vm.state, is: .locked)
        XCTAssertEqual(fake.stored.count, identityCountAfterUnlock)
        fake.onMutation = nil
    }

    /// A lock publishes nothing: it neither republishes the tree it tears
    /// down nor claims the active AutoFill pointer, so it takes no owner or
    /// list lock on the main actor (iOS backgrounding included).
    func testLockRequestLeavesTheCredentialStoreAndActivePointerAlone() async throws {
        let reference = try makeReference()
        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, reference.id)
        let otherDatabaseID = UUID()
        DatabaseListStore.activeAutoFillDatabaseID = otherDatabaseID
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            XCTFail("Locking must not republish the credential store")
        }

        vm.lockRequest(manuallyTriggered: true)

        XCTAssertState(vm.state, is: .locked)
        try? await Task.sleep(for: .milliseconds(200))
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, otherDatabaseID)
    }

    /// A staged edit is published at once, so dropping it at lock puts the
    /// saved tree's identities back, off the main actor, and the lock still
    /// clears the draft and everything that hangs off it.
    func testLockDroppingAPublishedDraftRepublishesTheSavedTree() async throws {
        let reference = try makeReference()
        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)
        let savedEntryIDs = Set(DatabaseViewModel.credentialStoreEntries(from: try XCTUnwrap(vm.rootGroup)).map(\.id))
        let parent = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Work" })
        var publishedDraft: [KPEntry] = []
        let draftPublished = expectation(description: "Staged draft published")
        CredentialIdentityStoreManager.populateObserver = { _, entries in
            publishedDraft = entries
            draftPublished.fulfill()
        }
        let unsavedID = try vm.createEntry(parentGroupID: parent.id, draft: EntryDraftPayload(
            title: "Unsaved", username: "unsaved-user", password: "unsaved-password",
            url: "https://unsaved.example.com"
        ))
        await fulfillment(of: [draftPublished], timeout: 10)
        XCTAssertTrue(publishedDraft.contains { $0.id == unsavedID })
        let republished = expectation(description: "Saved identities republished after the lock")
        CredentialIdentityStoreManager.populateObserver = { databaseID, entries in
            XCTAssertEqual(databaseID, reference.id)
            XCTAssertEqual(Set(entries.map(\.id)), savedEntryIDs)
            republished.fulfill()
        }

        vm.lockRequest(force: true, manuallyTriggered: true)

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
        XCTAssertNil(vm.mergeFailure)
        XCTAssertNil(vm.rootGroup)
        XCTAssertNil(vm.sessionKey)
        XCTAssertNil(vm.binaryPool)
        XCTAssertFalse(vm.isDirty)
        await fulfillment(of: [republished], timeout: 10)
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, reference.id)
    }

    /// On an incremental store every database keeps its own identities, so
    /// another database owning the pointer is no reason to keep the draft's:
    /// Lock and Discard drops them without claiming the pointer, even when
    /// the session is released right after the lock (a Mac window closed with
    /// Don't Save).
    func testLockAndDiscardDropsThePublishedDraftWhileAnotherDatabaseOwnsThePointer() async throws {
        let fake = FakeCredentialIdentityStore()
        CredentialIdentityStoreManager.storeProviderOverride = fake
        let sessions = DatabaseSessionStore()
        let referenceA = try makeReference()
        var sessionA: DatabaseViewModel? = sessions.adopt(try makeViewModel(reference: referenceA))
        let unsavedID = try await unlockWithPublishedDraft(try XCTUnwrap(sessionA), in: fake)
        let referenceB = try makeReference()
        await unlockAwaitingInitialPopulate(sessions.adopt(try makeViewModel(reference: referenceB)))
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, referenceB.id)
        try await awaitStoredDatabaseIDs(in: fake, toEqual: [referenceA.id, referenceB.id])
        XCTAssertTrue(storedEntryIDs(in: fake, database: referenceA.id).contains(unsavedID))

        try XCTUnwrap(sessionA).lockRequest(force: true, manuallyTriggered: true)
        XCTAssertState(try XCTUnwrap(sessionA).state, is: .locked)
        XCTAssertTrue(sessions.retire(referenceA.id, force: true))
        sessionA = nil

        let deadline = ContinuousClock.now + .seconds(10)
        while storedEntryIDs(in: fake, database: referenceA.id).contains(unsavedID), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        await CredentialIdentityStoreManager.waitForPendingMutations()
        let identitiesOfA = storedEntryIDs(in: fake, database: referenceA.id)
        XCTAssertFalse(identitiesOfA.contains(unsavedID), "The discarded draft's identity must not stay in the store")
        XCTAssertFalse(identitiesOfA.isEmpty, "The saved tree's identities must be put back")
        XCTAssertFalse(storedEntryIDs(in: fake, database: referenceB.id).isEmpty)
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, referenceB.id)
    }

    /// A store without incremental updates holds one database alone; a lock
    /// of a database that no longer owns it must not take it over.
    func testLockAndDiscardLeavesAWholeStoreOwnedByAnotherDatabase() async throws {
        let fake = FakeCredentialIdentityStore()
        fake.supportsIncrementalUpdatesValue = false
        CredentialIdentityStoreManager.storeProviderOverride = fake
        let referenceA = try makeReference()
        let sessionA = try makeViewModel(reference: referenceA)
        _ = try await unlockWithPublishedDraft(sessionA, in: fake)
        let referenceB = try makeReference()
        await unlockAwaitingInitialPopulate(try makeViewModel(reference: referenceB))
        try await awaitStoredDatabaseIDs(in: fake, toEqual: [referenceB.id])
        let republishSkipped = expectation(description: "Republish reached the manager")
        CredentialIdentityStoreManager.populateObserver = { databaseID, _ in
            XCTAssertEqual(databaseID, referenceA.id)
            republishSkipped.fulfill()
        }
        let callsBeforeLock = fake.calls

        sessionA.lockRequest(force: true, manuallyTriggered: true)

        await fulfillment(of: [republishSkipped], timeout: 10)
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls, callsBeforeLock, "A lock must not rewrite a store another database owns")
        XCTAssertEqual(storedDatabaseIDs(in: fake), [referenceB.id])
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, referenceB.id)
    }

    /// Unlocks, stages a new entry and waits until the store shows it.
    private func unlockWithPublishedDraft(
        _ viewModel: DatabaseViewModel, in fake: FakeCredentialIdentityStore
    ) async throws -> UUID {
        await unlockAwaitingInitialPopulate(viewModel)
        let databaseID = viewModel.databaseReference.id
        let parent = try XCTUnwrap(viewModel.visibleRootGroup?.groups.first { $0.name == "Work" })
        let unsavedID = try viewModel.createEntry(parentGroupID: parent.id, draft: EntryDraftPayload(
            title: "Unsaved", username: "unsaved-user", password: "unsaved-password",
            url: "https://unsaved.example.com"
        ))
        let deadline = ContinuousClock.now + .seconds(10)
        while !storedEntryIDs(in: fake, database: databaseID).contains(unsavedID), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(storedEntryIDs(in: fake, database: databaseID).contains(unsavedID), "The staged draft must be published")
        return unsavedID
    }

    private func storedRecordIdentifiers(in fake: FakeCredentialIdentityStore) -> [CredentialRecordIdentifier] {
        fake.stored.compactMap { identity in
            guard let recordIdentifier = identity.recordIdentifier,
                  case .current(let parsed) = CredentialRecordIdentifier.parse(recordIdentifier)
            else { return nil }
            return parsed
        }
    }

    private func storedEntryIDs(in fake: FakeCredentialIdentityStore, database: UUID) -> Set<UUID> {
        Set(storedRecordIdentifiers(in: fake).filter { $0.databaseID == database }.map(\.entryID))
    }

    private func storedDatabaseIDs(in fake: FakeCredentialIdentityStore) -> Set<UUID> {
        Set(storedRecordIdentifiers(in: fake).map(\.databaseID))
    }

    /// Mac system sleep locks every window's session; whichever locks last
    /// must not take the AutoFill pointer from the database that last
    /// published.
    func testSystemLockOfSeveralSessionsKeepsTheActiveAutoFillDatabase() async throws {
        #if os(iOS)
        let lockOnBackground = SettingsService.lockOnBackground
        SettingsService.lockOnBackground = true
        defer { SettingsService.lockOnBackground = lockOnBackground }
        #endif
        let store = DatabaseSessionStore()
        let referenceB = try makeReference()
        let sessionB = store.adopt(try makeViewModel(reference: referenceB))
        await unlockAwaitingInitialPopulate(sessionB)
        let referenceA = try makeReference()
        let sessionA = store.adopt(try makeViewModel(reference: referenceA))
        await unlockAwaitingInitialPopulate(sessionA)
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, referenceA.id)
        // B published last; the fan-out locks A after it.
        sessionB.populateCredentialStoreIfUnlocked()
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, referenceB.id)
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            XCTFail("A system lock must not republish any session")
        }

        store.handleAppDidEnterBackground()

        XCTAssertState(sessionA.state, is: .locked)
        XCTAssertState(sessionB.state, is: .locked)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, referenceB.id)
    }

    /// Polls the fake store until the set of database ids owning its tagged
    /// identities equals `expected`. The manager's writes are fire-and-forget
    /// `Task`s, so the store settles a little after `populateObserver` fires.
    private func awaitStoredDatabaseIDs(
        in store: FakeCredentialIdentityStore,
        toEqual expected: Set<UUID>,
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        var observed: Set<UUID> = []

        while ContinuousClock.now < deadline {
            observed = Set(store.stored.compactMap { identity -> UUID? in
                guard let recordIdentifier = identity.recordIdentifier,
                      case .current(let parsed) = CredentialRecordIdentifier.parse(recordIdentifier)
                else { return nil }
                return parsed.databaseID
            })
            if observed == expected { return }
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTFail(
            "Timed out waiting for the store to hold identities of \(expected); it held \(observed)",
            file: file,
            line: line
        )
    }

    /// Most edits change no credential identity: staging and saving them must
    /// leave the system store alone, while an edit that does change the set
    /// is still published at once.
    func testEditsThatChangeNoIdentityDoNotRepublishTheStore() async throws {
        let fake = FakeCredentialIdentityStore()
        CredentialIdentityStoreManager.storeProviderOverride = fake
        let reference = try makeReference()
        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls.count, 1, "The unlock publishes")

        let entry = try XCTUnwrap(vm.rootGroup?.allEntries.first)
        try vm.applyEntryEdit(.setEntryIcon(entryID: entry.id, icon: .standard(iconID: 7)))
        try await vm.save()
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls.count, 1, "An icon edit and its save change no identity")

        let rootGroupID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.applyEntryEdit(.createEntry(
            parentGroupID: rootGroupID,
            draft: EntryDraftPayload(title: "New Site", username: "new-user", password: "secret",
                                     url: "https://new-site.example.com")
        ))
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls.count, 2, "A staged entry with a credential is published at once")
        XCTAssertTrue(fake.stored.contains {
            ($0 as? ASPasswordCredentialIdentity)?.serviceIdentifier.identifier == "https://new-site.example.com"
        })

        try await vm.save()
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls.count, 2, "Saving the published draft republishes nothing")

        // A refresh that takes the active pointer over always writes.
        DatabaseListStore.activeAutoFillDatabaseID = nil
        try vm.applyEntryEdit(.setEntryIcon(entryID: entry.id, icon: .standard(iconID: 9)))
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls.count, 3)
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, reference.id)

        // An explicit refresh always writes.
        vm.populateCredentialStoreIfUnlocked()
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls.count, 4)
    }

    func testGlobalToggleOnRefreshesOnlyUnlockedEnabledDatabase() async throws {
        // The Settings screen's Quick AutoFill "on" handler calls
        // populateCredentialStoreIfUnlocked() on the open session. The silent
        // half (open database disabled in the registry) is pinned by
        // testPopulateCredentialStoreIfUnlockedRereadsFlagFromRegistry.
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)

        let refreshExpectation = expectation(description: "Toggle-on refresh populated the open database")
        var observedDatabaseID: UUID?
        var didObserveRefresh = false
        CredentialIdentityStoreManager.populateObserver = { databaseID, _ in
            guard didObserveRefresh == false else { return }
            didObserveRefresh = true
            observedDatabaseID = databaseID
            refreshExpectation.fulfill()
        }

        vm.populateCredentialStoreIfUnlocked()

        await fulfillment(of: [refreshExpectation], timeout: 30)
        XCTAssertEqual(observedDatabaseID, reference.id)
    }

    func testToggleOnOfOpenDatabaseRefreshesImmediatelyThroughHandler() async throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)

        let listViewModel = DatabaseListViewModel()
        var handlerInvocations: [UUID] = []
        // The AppRootView wiring: refresh immediately when the just-enabled
        // database is the currently unlocked session, no-op otherwise.
        listViewModel.autoFillEnabledRefreshHandler = { databaseID in
            handlerInvocations.append(databaseID)
            guard databaseID == vm.databaseReference.id else { return }
            vm.populateCredentialStoreIfUnlocked()
        }

        let refreshExpectation = expectation(description: "Re-enabling the open database republished immediately")
        var observedDatabaseID: UUID?
        var didObserveRefresh = false
        CredentialIdentityStoreManager.populateObserver = { databaseID, _ in
            guard didObserveRefresh == false else { return }
            didObserveRefresh = true
            observedDatabaseID = databaseID
            refreshExpectation.fulfill()
        }

        await listViewModel.setAutoFillEnabled(false, for: reference)
        await listViewModel.setAutoFillEnabled(true, for: try XCTUnwrap(listViewModel.databases.first { $0.id == reference.id }))

        await fulfillment(of: [refreshExpectation], timeout: 30)
        XCTAssertEqual(observedDatabaseID, reference.id)
        XCTAssertEqual(handlerInvocations, [reference.id], "The handler runs only for the enable")
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, reference.id)
    }

    func testToggleOnOfNonOpenDatabaseStaysLazy() async throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let backgroundReference = try makeReference(autoFillEnabled: false)
        DatabaseListStore.testUpsert(backgroundReference)

        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)

        let listViewModel = DatabaseListViewModel()
        var handlerInvocations: [UUID] = []
        listViewModel.autoFillEnabledRefreshHandler = { databaseID in
            handlerInvocations.append(databaseID)
            guard databaseID == vm.databaseReference.id else { return }
            vm.populateCredentialStoreIfUnlocked()
        }
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            XCTFail("Enabling a database that is not the open session must stay lazy")
        }

        await listViewModel.setAutoFillEnabled(true, for: backgroundReference)

        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(handlerInvocations, [backgroundReference.id])
        let storedBackgroundReference = try XCTUnwrap(
            DatabaseListStore.databases.first(where: { $0.id == backgroundReference.id })
        )
        XCTAssertTrue(storedBackgroundReference.autoFillEnabled, "The enable itself must still persist")
    }

    func testToggleOffOfBackgroundDatabaseTriggersRemovalNotClear() async throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let backgroundReference = try makeReference()
        DatabaseListStore.testUpsert(backgroundReference)

        let vm = try makeViewModel(reference: reference)
        await unlockAwaitingInitialPopulate(vm)
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, reference.id)

        let listViewModel = DatabaseListViewModel()
        var handlerInvocations: [UUID] = []
        listViewModel.autoFillEnabledRefreshHandler = { databaseID in
            handlerInvocations.append(databaseID)
        }
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            XCTFail("Disabling a background database must not repopulate anything")
        }
        CredentialIdentityStoreManager.clearObserver = {
            XCTFail("Disabling one database must not clear the whole credential store")
        }
        let removalExpectation = expectation(description: "Targeted removal for the disabled background database")
        var observedRemoval: (databaseID: UUID, includingLegacyIdentifiers: Bool)?
        var didObserveRemoval = false
        CredentialIdentityStoreManager.removeDatabaseObserver = { databaseID, includingLegacyIdentifiers in
            guard didObserveRemoval == false else { return }
            didObserveRemoval = true
            observedRemoval = (databaseID, includingLegacyIdentifiers)
            removalExpectation.fulfill()
        }

        await listViewModel.setAutoFillEnabled(false, for: backgroundReference)

        await fulfillment(of: [removalExpectation], timeout: 30)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(observedRemoval?.databaseID, backgroundReference.id)
        XCTAssertEqual(observedRemoval?.includingLegacyIdentifiers, false)
        XCTAssertTrue(handlerInvocations.isEmpty, "The refresh handler runs only for enables")
        XCTAssertEqual(DatabaseListStore.activeAutoFillDatabaseID, reference.id)
    }

    func testUnlockWithWrongPasswordTransitionsToError() async throws {
        let vm = try makeViewModel()
        let data = try Data(contentsOf: fixtureURL())
        let fullSHA256 = FileDigest.sha256(data).hexString
        let expectedSHA256Prefix = String(fullSHA256.prefix(16))

        await vm.unlock(password: "wrong-password")

        guard case .error(let failure) = vm.state else {
            XCTFail("Expected .error state")
            return
        }
        XCTAssertEqual(failure.category, .authentication)
        XCTAssertEqual(failure.errorCode, "auth.invalid_credentials")
        XCTAssertEqual(vm.failedAttempts, 1)
        XCTAssertNil(vm.rootGroup)

        let diagnostics = try XCTUnwrap(failure.diagnostics)
        XCTAssertTrue(diagnostics.details.contains("Unlock Method: password"))
        XCTAssertTrue(diagnostics.details.contains("Password Supplied: yes"))
        XCTAssertTrue(diagnostics.details.contains("Key File Supplied: no"))
        XCTAssertTrue(diagnostics.details.contains("Failed Attempts Before Attempt: 0"))
        XCTAssertTrue(diagnostics.details.contains("Database Source: local"))
        XCTAssertTrue(diagnostics.details.contains("Encrypted File Bytes: \(data.count)"))
        XCTAssertTrue(diagnostics.details.contains("Encrypted File SHA-256 Prefix: \(expectedSHA256Prefix)"))
        XCTAssertTrue(diagnostics.details.contains("KDBX Header: version=KDBX"))
        XCTAssertFalse(diagnostics.details.contains(fullSHA256))
        XCTAssertTrue(failure.copyableDetails.contains("Diagnostics:"))
    }

    func testCloudParseFailureIncludesSyncDiagnosticsWithoutPrivateIdentifiers() async throws {
        let remoteRev = "rev-1234567890abcdef"
        let remoteHash = "hash-abcdefghijklmnop"
        let lastSyncedAt = Date(timeIntervalSince1970: 123)
        let invalidData = Data("not-a-kdbx".utf8)
        let observedReference = makeCloudReference()
        DatabaseListStore.testUpsert(observedReference)
        let resolvedReference = {
            var reference = observedReference
            reference.updateCloudSyncMetadata { $0.remoteRev = remoteRev }
            reference.updateCloudSyncMetadata { metadata in
                metadata.remoteContentHash = remoteHash
                metadata.lastSyncedAt = lastSyncedAt
            }
            return reference
        }()
        let cacheURL = DatabaseListStore.cacheLocation(for: resolvedReference)

        let vm = DatabaseViewModel(
            databaseReference: observedReference,
            cloudSyncOperation: { _, _ in
                CloudSyncResolution(
                    reference: resolvedReference,
                    localURL: cacheURL,
                    data: invalidData,
                    status: .downloaded
                )
            }
        )

        await vm.unlock(password: fixturePassword)

        guard case .error(let failure) = vm.state else {
            XCTFail("Expected .error state")
            return
        }

        let diagnostics = try XCTUnwrap(failure.diagnostics)
        XCTAssertTrue(diagnostics.details.contains("Database Source: cloud"))
        XCTAssertTrue(diagnostics.details.contains("Cloud Provider: Dropbox"))
        XCTAssertTrue(diagnostics.details.contains("Cloud Sync Status: downloaded"))
        XCTAssertTrue(diagnostics.details.contains("Remote Revision Prefix: \(String(remoteRev.prefix(12)))"))
        XCTAssertTrue(diagnostics.details.contains("Remote Content Hash Prefix: \(String(remoteHash.prefix(12)))"))
        XCTAssertTrue(diagnostics.details.contains("Encrypted File Bytes: \(invalidData.count)"))
        XCTAssertFalse(diagnostics.details.contains(remoteRev))
        XCTAssertFalse(diagnostics.details.contains(remoteHash))
        XCTAssertFalse(diagnostics.details.contains("/Vaults/vault.kdbx"))
        XCTAssertFalse(diagnostics.details.contains("acct-1"))
        XCTAssertFalse(diagnostics.details.contains("fileId"))
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == observedReference.id })
        XCTAssertEqual(current.cloudSyncMetadata?.remoteRev, remoteRev)
        XCTAssertEqual(current.cloudSyncMetadata?.remoteContentHash, remoteHash)
        XCTAssertEqual(current.cloudSyncMetadata?.lastSyncedAt, lastSyncedAt)
    }

    func testCloudParseFailureRejectsForeignResolutionMetadata() async throws {
        let observed = makeCloudReference(remoteRev: "observed-revision")
        DatabaseListStore.testUpsert(observed)
        var foreign = makeCloudReference(remoteRev: "foreign-revision-private")
        foreign.updateCloudSyncMetadata { $0.remoteContentHash = "foreign-hash-private" }
        let cacheURL = DatabaseListStore.cacheLocation(for: observed)
        let invalidData = Data("not-a-kdbx".utf8)
        let resolved = foreign
        let vm = DatabaseViewModel(databaseReference: observed, cloudSyncOperation: { _, _ in
            CloudSyncResolution(reference: resolved, localURL: cacheURL, data: invalidData, status: .downloaded)
        })
        await vm.unlock(password: fixturePassword)
        guard case .error(let failure) = vm.state else { return XCTFail("Expected parse failure") }
        let details = try XCTUnwrap(failure.diagnostics).details
        XCTAssertFalse(details.contains("foreign-revi"))
        XCTAssertFalse(details.contains("foreign-hash"))
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == observed.id })
        XCTAssertEqual(current.cloudSyncMetadata, observed.cloudSyncMetadata)
        XCTAssertFalse(DatabaseListStore.databases.contains { $0.id == resolved.id })
    }

    func testBiometricFailureDiagnosticsDescribeBiometricMethodWithoutPasswordOrKeyFileData() throws {
        let diagnostics = DatabaseOpenDiagnostics.make(
            reference: try makeReference(),
            unlockMethod: .biometrics,
            passwordSupplied: false,
            keyFileSupplied: false,
            failedAttemptsBeforeAttempt: 0,
            encryptedData: nil,
            cloudSyncStatus: nil
        )

        let failure = DatabaseOpenFailure.classify(
            LAError(.biometryNotAvailable),
            isCloudBacked: false,
            diagnostics: diagnostics
        )

        let details = try XCTUnwrap(failure.diagnostics?.details)
        XCTAssertEqual(failure.category, DatabaseOpenFailure.Category.biometric)
        XCTAssertTrue(details.contains("Unlock Method: biometrics"))
        XCTAssertTrue(details.contains("Password Supplied: no"))
        XCTAssertTrue(details.contains("Key File Supplied: no"))
        XCTAssertFalse(details.contains(fixturePassword))
        XCTAssertFalse(details.localizedCaseInsensitiveContains("key file data"))
    }

    func testMalformedXMLKeyFileFailureKeepsItsActionableMessage() {
        let failure = DatabaseOpenFailure.classify(
            KDBXKeyFile.KeyFileError.xmlKeyDataInvalid,
            isCloudBacked: false
        )

        XCTAssertEqual(failure.summary, "Key file XML contains invalid key data")
        XCTAssertEqual(failure.errorCode, "key_file.invalid_xml_data")
        XCTAssertEqual(failure.category, .fileAccess)
        XCTAssertFalse(failure.countsTowardFailedAttempts)
        XCTAssertFalse(failure.canChooseDifferentFile)
        XCTAssertTrue(failure.canRetryUnlock)
    }

    func testUnsupportedKeyFileVersionNamesTheProblem() {
        let failure = DatabaseOpenFailure.classify(KDBXKeyFile.KeyFileError.xmlVersionUnsupported, isCloudBacked: false)

        XCTAssertEqual(failure.summary, "This key file uses a version KeeForge does not support.")
        XCTAssertEqual(failure.errorCode, "key_file.unsupported_version")
        XCTAssertFalse(failure.countsTowardFailedAttempts)
    }

    /// A damaged or oversized KDBX file is a KeePass database KeeForge could
    /// not read, not "Not a KeePass Database".
    func testDamagedHeaderAndOversizedPayloadAreReadFailuresNotWrongFormat() {
        for error in [KDBXContainer.ParseError.headerHashMismatch, .decompressedPayloadTooLarge] {
            let failure = DatabaseOpenFailure.classify(error, isCloudBacked: false)
            XCTAssertEqual(failure.errorCode, "open.parse_failed", "\(error)")
            XCTAssertFalse(failure.countsTowardFailedAttempts, "\(error)")
        }
    }

    func testTwofishHeaderDiagnosticsUseRecognizedCipherName() throws {
        let loaded = try KDBXCompatibilitySupport.load(
            .syntheticTwofish,
            bundle: Bundle(for: Self.self)
        )
        let diagnostics = DatabaseOpenDiagnostics.make(
            reference: try makeReference(),
            unlockMethod: .password,
            passwordSupplied: true,
            keyFileSupplied: false,
            failedAttemptsBeforeAttempt: 0,
            encryptedData: loaded.sourceData,
            cloudSyncStatus: nil
        )

        XCTAssertTrue(diagnostics.details.contains("cipher=Twofish-256-CBC"))
        XCTAssertFalse(diagnostics.details.contains("cipher=unknown"))
    }

    func testCloudUnlockShowsProviderSpecificSyncMessageBeforeDecryption() async throws {
        let reference = makeCloudReference()
        let data = try Data(contentsOf: fixtureURL())
        let syncStarted = expectation(description: "Cloud sync started")
        let gate = AsyncGate()
        let vm = DatabaseViewModel(
            databaseReference: reference,
            cloudSyncOperation: { reference, _ in
                await gate.pause(started: syncStarted)
                return CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: data,
                    status: .downloaded
                )
            }
        )

        let unlockTask = Task {
            await vm.unlock(password: fixturePassword)
        }

        await fulfillment(of: [syncStarted], timeout: 1)
        await gate.waitUntilPaused()

        XCTAssertState(vm.state, is: .unlocking)
        XCTAssertEqual(vm.unlockStatusMessage, DatabaseViewModel.syncStatusMessage(for: reference))

        await gate.resume()
        await unlockTask.value

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.unlockStatusMessage, DatabaseViewModel.decryptingStatusMessage)
    }

    func testCloudUnlockShowsOfflineBannerWhenCachedCopyDecryptsSuccessfully() async throws {
        let reference = makeCloudReference()
        let data = try Data(contentsOf: fixtureURL())
        let vm = DatabaseViewModel(
            databaseReference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: data,
                    status: .offlineCached
                )
            }
        )

        await vm.unlock(password: fixturePassword)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.cloudSyncBannerText, CloudSyncResolution.offlineCachedBannerMessage)
    }

    func testCloudUnlockTransitionsToErrorWhenSyncFails() async {
        let vm = DatabaseViewModel(
            databaseReference: makeCloudReference(),
            cloudSyncOperation: { _, _ in
                throw CloudProviderError.fileNotFound
            }
        )

        await vm.unlock(password: fixturePassword)

        guard case .error(let failure) = vm.state else {
            XCTFail("Expected .error state")
            return
        }
        XCTAssertEqual(failure.category, .cloud)
        XCTAssertEqual(failure.errorCode, "cloud.file_not_found")
        XCTAssertEqual(vm.failedAttempts, 0)
        XCTAssertNil(vm.rootGroup)
    }

    func testCloudUnlockTransitionsToErrorWhenDownloadedDataCannotBeParsed() async {
        let reference = makeCloudReference()
        let vm = DatabaseViewModel(
            databaseReference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: Data("not-a-kdbx".utf8),
                    status: .downloaded
                )
            }
        )

        await vm.unlock(password: fixturePassword)

        guard case .error(let failure) = vm.state else {
            XCTFail("Expected .error state")
            return
        }
        XCTAssertEqual(failure.errorCode, "format.invalid_signature")
        XCTAssertEqual(vm.failedAttempts, 0)
        XCTAssertNil(vm.rootGroup)
        XCTAssertNil(vm.cloudSyncBannerText)
    }

    func testFileAccessErrorDoesNotIncrementFailedAttempts() async throws {
        var reference = try makeReference()
        reference.bookmarkData = Data("invalid-bookmark".utf8)
        DatabaseListStore.testUpsert(reference)

        try writeAtomicallyAndDurably(Data(contentsOf: fixtureURL()), to: DatabaseListStore.cacheLocation(for: reference), directoryAnchor: AppGroupContainer.url)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        guard case .error(let failure) = vm.state else {
            XCTFail("Expected .error state")
            return
        }

        XCTAssertEqual(failure.category, .fileAccess)
        XCTAssertEqual(vm.failedAttempts, 0)
        XCTAssertNil(vm.lockoutUntil)
    }

    #if os(iOS)
    func testSearchListDoesNotResolveOffscreenRows() async throws {
        for usesSelection in [false, true] {
            var entries = (0..<5_000).map { KPEntry(title: "Account \($0)", username: "user\($0)") }
            entries[4_999].username = "{REF:U@T:Account 0}"
            let vm = try await makeInjectedViewModel(rootGroup: KPGroup(name: "Accounts", entries: entries))
            vm.searchText = "account"
            let host = UIHostingController(rootView: EntryListView(
                entries: vm.searchResults,
                viewModel: vm,
                onSelectEntry: usesSelection ? { _ in } : nil
            ))
            _ = host.sizeThatFits(in: CGSize(width: 375, height: 650))
            XCTAssertFalse(try hasBuiltFieldReferenceCache(vm),
                           "List must defer offscreen row data, selection=\(usesSelection)")
            XCTAssertEqual(vm.resolvingFieldReferences(entries[4_999].username), "user0")
            vm.lock()
        }
    }

    func testBrowseListsDoNotResolveOffscreenRows() async throws {
        let totpConfig = TOTPConfig(
            secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: SymmetricKey(size: .bits256))
        )
        // Three rows fit on screen, so the referencing one renders; of 5,000 it must not.
        for rowCount in [3, 5_000] {
            // Mid-list under every sort order and direction, which persist across tests.
            let reference = "{REF:U@T:Account 0000}"
            func makeEntries() -> [KPEntry] {
                var entries = (0..<rowCount).map {
                    KPEntry(
                        title: String(format: "Account %04d", $0),
                        username: "user\($0)",
                        totpConfig: totpConfig,
                        creationTime: Date(timeIntervalSinceReferenceDate: TimeInterval($0)),
                        lastModificationTime: Date(timeIntervalSinceReferenceDate: TimeInterval($0))
                    )
                }
                entries[rowCount / 2].username = reference
                return entries
            }
            let binID = UUID()
            let vm = try await makeInjectedViewModel(rootGroup: KPGroup(
                name: "Accounts",
                entries: makeEntries(),
                groups: [KPGroup(id: binID, name: "Recycle Bin", entries: makeEntries())],
                recycleBinUUID: binID
            ))
            let collections: [DatabaseCollection?] = [nil, .allEntries, .verificationCodes, .recycleBin]
            for collection in collections {
                for usesSelection in [false, true] {
                    // Drops the reference cache the previous list may have built.
                    try await vm.reloadDiscardingDraft()
                    // In a window, so the list also builds the rows it shows.
                    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 650))
                    window.rootViewController = UIHostingController(rootView: GroupListView(
                        groupID: try XCTUnwrap(vm.visibleRootGroupID),
                        collection: collection,
                        viewModel: vm,
                        onSelectEntry: usesSelection ? { _ in } : nil
                    ))
                    window.isHidden = false
                    window.layoutIfNeeded()
                    XCTAssertEqual(try hasBuiltFieldReferenceCache(vm), rowCount == 3,
                                   "List must build only the rows it shows, collection=\(collection?.rawValue ?? "root") selection=\(usesSelection) rows=\(rowCount)")
                    window.isHidden = true
                    window.rootViewController = nil
                }
            }
            _ = vm.resolvingFieldReferences(reference)
            XCTAssertTrue(try hasBuiltFieldReferenceCache(vm))
            vm.lock()
        }
    }

    /// Whether anything has resolved a field reference this session; a row
    /// that renders a referencing username builds the session's reference cache.
    private func hasBuiltFieldReferenceCache(_ viewModel: DatabaseViewModel) throws -> Bool {
        let cache = try XCTUnwrap(
            Mirror(reflecting: viewModel).children.first { $0.label == "fieldReferenceResolver" },
            "Resolver storage was renamed; update this rendering probe."
        )
        XCTAssertTrue(type(of: cache.value) == Optional<FieldReferenceResolver>.self,
                      "Resolver storage must remain Optional<FieldReferenceResolver>; update this rendering probe.")
        return Mirror(reflecting: cache.value).children.isEmpty == false
    }
    #endif

    func testSearchResultsMatchesEntryFieldsCaseInsensitively() async throws {
        let entry = KPEntry(
            title: "titleNeedle",
            username: "usernameNeedle",
            url: "https://urlNeedle.example",
            notes: "notesNeedle"
        )
        let root = KPGroup(name: "Search", entries: [entry, KPEntry(title: "Unrelated")])
        let vm = try await makeInjectedViewModel(rootGroup: root)
        guard case .unlocked = vm.state else {
            return XCTFail("Expected unlocked state before search")
        }

        for query in ["TiTlEnEeDlE", "UsErNaMeNeEdLe", "UrLnEeDlE", "NoTeSnEeDlE"] {
            vm.searchText = query
            XCTAssertEqual(vm.searchResults.map(\.id), [entry.id], query)
        }

        vm.searchText = ""
        XCTAssertTrue(vm.searchResults.isEmpty)

        vm.searchText = "___no_match___"
        XCTAssertTrue(vm.searchResults.isEmpty)
    }

    func testSearchResultsMatchDiacriticInsensitively() async throws {
        let created = try await DatabaseCreationService.create(
            request: DatabaseCreationRequest(
                displayName: "Diacritics",
                destination: .appOnlyAcknowledged,
                password: "diacritics password"
            )
        )
        let vm = DatabaseViewModel(createdDatabase: created)
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Café Münchén")
            )
        )

        for query in ["Café", "cafe", "CAFÉ", "Münchén", "munchen"] {
            vm.searchText = query
            XCTAssertTrue(
                vm.searchResults.contains(where: { $0.title == "Café Münchén" }),
                "Expected diacritic-insensitive match for query \"\(query)\""
            )
        }
    }

    func testEntryEditRefreshesTitleUsernameSearchAndSort() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Entry Refresh")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Zulu", username: "old-user")
            )
        )
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Bravo", username: "other-user")
            )
        )

        let editedEntryID = try XCTUnwrap(
            vm.group(withID: parentGroupID)?.entries.first(where: { $0.title == "Zulu" })?.id
        )
        vm.sortOrder = .title
        vm.sortAscending = true
        vm.searchText = "old-user"
        XCTAssertEqual(vm.searchResults.map(\.id), [editedEntryID])

        try vm.applyEntryEdit(
            .updateEntry(
                entryID: editedEntryID,
                draft: EntryDraftPayload(title: "Alpha", username: "new-user")
            )
        )

        let editedEntry = try XCTUnwrap(vm.entry(withID: editedEntryID))
        XCTAssertEqual(editedEntry.title, "Alpha")
        XCTAssertEqual(editedEntry.username, "new-user")
        XCTAssertTrue(vm.searchResults.isEmpty)

        vm.searchText = "new-user"
        XCTAssertEqual(vm.searchResults.map(\.id), [editedEntryID])
        XCTAssertEqual(
            vm.sortedEntries(vm.group(withID: parentGroupID)?.entries ?? []).map(\.title),
            ["Alpha", "Bravo"]
        )
    }

    // MARK: - Tag index

    func testTagIndexListsDistinctTagsWithCounts() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Index")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Alpha", tags: ["Work", "shared"])
            )
        )
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Beta", tags: ["work", "shared"])
            )
        )
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Gamma", tags: ["Personal", "Personal"])
            )
        )

        XCTAssertEqual(Set(vm.allTags), ["Work", "work", "shared", "Personal"])
        XCTAssertEqual(vm.entryCount(forTag: "shared"), 2)
        XCTAssertEqual(vm.entryCount(forTag: "Work"), 1, "Tag identity is exact-string, so case variants stay apart")
        XCTAssertEqual(vm.entryCount(forTag: "work"), 1)
        XCTAssertEqual(
            vm.entryCount(forTag: "Personal"),
            1,
            "An entry repeating a tag — as foreign files do — still counts once"
        )
        XCTAssertEqual(vm.entries(withTag: "shared").map(\.title), ["Alpha", "Beta"])
        XCTAssertEqual(vm.entryCount(forTag: "absent"), 0)
        XCTAssertTrue(vm.entries(withTag: "absent").isEmpty)
    }

    func testTagIndexIgnoresEntriesInTheRecycleBin() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Recycle")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Doomed", tags: ["recycled-only", "kept"])
            )
        )
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Survivor", tags: ["kept"])
            )
        )
        let doomed = try XCTUnwrap(vm.visibleRootGroup?.entries.first(where: { $0.title == "Doomed" }))

        try vm.deleteEntry(doomed.id, sendToRecycleBin: true)

        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: doomed.id))
        XCTAssertFalse(vm.allTags.contains("recycled-only"))
        XCTAssertFalse(
            vm.tagsInDisplayOrder.contains("recycled-only"),
            "The editor's suggestion pool is this same index, so a recycled-only tag is never suggested either"
        )
        XCTAssertEqual(vm.entryCount(forTag: "recycled-only"), 0)
        XCTAssertTrue(vm.entries(withTag: "recycled-only").isEmpty)
        XCTAssertEqual(vm.entryCount(forTag: "kept"), 1, "The surviving entry still carries the shared tag")

        vm.searchText = "recycled-only"
        XCTAssertTrue(vm.searchResults.isEmpty)
    }

    func testTagIndexUpdatesAfterAnEditAddsAndRemovesATag() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Updates")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Mutable", tags: ["first"])
            )
        )
        let entryID = try XCTUnwrap(vm.visibleRootGroup?.entries.first(where: { $0.title == "Mutable" })?.id)

        try vm.applyEntryEdit(
            .updateEntry(
                entryID: entryID,
                draft: EntryDraftPayload(title: "Mutable", tags: ["first", "second"])
            )
        )

        XCTAssertEqual(Set(vm.allTags), ["first", "second"])
        XCTAssertEqual(vm.entries(withTag: "second").map(\.id), [entryID])

        try vm.applyEntryEdit(
            .updateEntry(
                entryID: entryID,
                draft: EntryDraftPayload(title: "Mutable", tags: ["second"])
            )
        )

        XCTAssertEqual(vm.allTags, ["second"])
        XCTAssertEqual(vm.entryCount(forTag: "first"), 0)
    }

    func testTagIndexIsEmptyForADatabaseWithoutTags() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Free")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        XCTAssertTrue(vm.allTags.isEmpty, "A freshly created database carries no tags")

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Plain")
            )
        )

        XCTAssertTrue(vm.allTags.isEmpty)
        XCTAssertEqual(vm.entryCount(forTag: "anything"), 0)
        XCTAssertTrue(vm.entries(withTag: "anything").isEmpty)
    }

    func testSearchMatchesTagsCaseAndDiacriticInsensitively() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Search")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Bank", tags: ["Réunion Trip"])
            )
        )
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Untagged")
            )
        )

        // Full tag text, then a partial one, each folded like the other fields.
        for query in ["Réunion Trip", "reunion trip", "RÉUN", "trip"] {
            vm.searchText = query
            XCTAssertEqual(
                vm.searchResults.map(\.title),
                ["Bank"],
                "Expected the tag to match query \"\(query)\""
            )
        }

        vm.searchText = "___no_match___"
        XCTAssertTrue(vm.searchResults.isEmpty)
    }

    func testSearchIgnoresATagThatSurvivesOnlyInEntryHistory() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag History")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Historic", tags: ["retired-tag"])
            )
        )
        let entryID = try XCTUnwrap(vm.visibleRootGroup?.entries.first(where: { $0.title == "Historic" })?.id)

        try vm.applyEntryEdit(
            .updateEntry(
                entryID: entryID,
                draft: EntryDraftPayload(title: "Historic", tags: ["current-tag"])
            )
        )

        let historySnapshot = try XCTUnwrap(vm.entry(withID: entryID)?.history.first)
        XCTAssertEqual(
            historySnapshot.tags,
            ["retired-tag"],
            "Precondition: the replaced tag lives on in the history snapshot"
        )

        XCTAssertFalse(vm.allTags.contains("retired-tag"))
        vm.searchText = "retired-tag"
        XCTAssertTrue(vm.searchResults.isEmpty)

        vm.searchText = "current-tag"
        XCTAssertEqual(vm.searchResults.map(\.id), [entryID])
    }

    // MARK: - Tag browser

    func testTagsInDisplayOrderSortsFinderStyle() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Sort")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(
                    title: "Sorted",
                    tags: ["tag10", "Banana", "tag2", "apple"]
                )
            )
        )

        XCTAssertEqual(
            vm.tagsInDisplayOrder,
            ["apple", "Banana", "tag2", "tag10"],
            "Finder-style: case-insensitive (apple before Banana) and numeric-aware (tag2 before tag10)"
        )
    }

    func testTagsInDisplayOrderKeepsCaseVariantsAdjacentAndStable() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Sort Variants")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(
                    title: "Variants",
                    tags: ["zeta", "Work", "Éclair", "work", "alpha", "WORK"]
                )
            )
        )
        let firstOrder = vm.tagsInDisplayOrder

        // Which case variant wins is the comparator's business (it is a stable,
        // documented tiebreak, not a product decision); what the browser
        // promises is that they land next to each other, with the accented tag
        // collated against its base letter rather than dumped after `z`.
        XCTAssertEqual(
            firstOrder.map { $0.lowercased() },
            ["alpha", "éclair", "work", "work", "work", "zeta"]
        )
        XCTAssertEqual(Set(firstOrder).count, 6, "Case variants stay distinct tags")

        // An unrelated edit rebuilds the index, reordering the dictionary the
        // tags come out of; the tiebreak has to keep the display order put.
        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Unrelated")
            )
        )

        XCTAssertEqual(vm.tagsInDisplayOrder, firstOrder)
    }

    // MARK: - macOS menu-bar command targets

    func testDeletableSelectionPrefersTheSelectedEntryOverTheSelectedGroup() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Delete Target")
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Work", in: rootID)
        let groupID = try XCTUnwrap(vm.visibleRootGroup?.groups.first(where: { $0.name == "Work" })?.id)

        try vm.applyEntryEdit(
            .createEntry(parentGroupID: groupID, draft: EntryDraftPayload(title: "GitHub"))
        )
        let entryID = try XCTUnwrap(vm.group(withID: groupID)?.entries.first?.id)

        vm.workspace.selectedGroupID = groupID
        XCTAssertEqual(vm.deletableSelection, .group(groupID))

        vm.workspace.selectedEntryID = entryID
        XCTAssertEqual(vm.deletableSelection, .entry(entryID))
    }

    func testDeletableSelectionIsNilForAGroupThatCannotBeDeleted() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Protected Delete Target")
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)

        vm.workspace.selectedGroupID = rootID

        XCTAssertTrue(vm.isGroupProtectedFromDeletion(groupID: rootID))
        XCTAssertNil(vm.deletableSelection, "⌘⌫ must not offer to delete the vault root")
    }

    func testCanEditSelectedEntryRequiresALiveEntrySelection() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Edit Target")
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)

        XCTAssertFalse(vm.canEditSelectedEntry, "⌘E is off with nothing selected")

        try vm.applyEntryEdit(
            .createEntry(parentGroupID: rootID, draft: EntryDraftPayload(title: "GitHub"))
        )
        let entryID = try XCTUnwrap(vm.visibleRootGroup?.entries.first?.id)
        vm.workspace.selectedEntryID = entryID

        XCTAssertTrue(vm.canEditSelectedEntry)
    }

    func testWorkspaceCommandsRespectSessionAndReadOnlyGuards() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.workspace.selectedEntryID = try XCTUnwrap(vm.currentRootGroup?.allEntries.first?.id)

        func requestCommands() {
            vm.requestNewEntry()
            vm.requestNewGroup()
            vm.requestEntryEdit()
            vm.requestDeleteSelection()
        }
        requestCommands()
        XCTAssertEqual(vm.workspace.newEntryRequestID, 1)
        XCTAssertEqual(vm.workspace.newGroupRequestID, 1)
        XCTAssertEqual(vm.workspace.editEntryRequestID, 1)
        XCTAssertEqual(vm.workspace.deleteSelectionRequestID, 1)

        DatabaseListStore.testUpsert(vm.databaseReference)
        vm.setReadOnly(true)
        XCTAssertTrue(vm.isReadOnly)
        requestCommands()
        XCTAssertEqual(vm.workspace.newEntryRequestID, 1)
        XCTAssertEqual(vm.workspace.newGroupRequestID, 1)
        XCTAssertEqual(vm.workspace.editEntryRequestID, 1)
        XCTAssertEqual(vm.workspace.deleteSelectionRequestID, 1)

        vm.lock()
        requestCommands()
        XCTAssertEqual(vm.workspace.newEntryRequestID, 1)
        XCTAssertEqual(vm.workspace.newGroupRequestID, 1)
        XCTAssertEqual(vm.workspace.editEntryRequestID, 1)
        XCTAssertEqual(vm.workspace.deleteSelectionRequestID, 1)
    }

    func testSelectedTagAndSelectedGroupAreMutuallyExclusive() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Selection")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Tagged", tags: ["selected"])
            )
        )
        let entryID = try XCTUnwrap(vm.visibleRootGroup?.entries.first(where: { $0.title == "Tagged" })?.id)
        vm.workspace.selectedGroupID = parentGroupID
        vm.workspace.selectedEntryID = entryID

        vm.workspace.selectedTag = "selected"

        XCTAssertNil(vm.workspace.selectedGroupID, "Selecting a tag clears the sidebar's group selection")
        XCTAssertNil(vm.workspace.selectedEntryID, "Selecting a tag clears the entry selection, like switching groups")

        vm.workspace.selectedGroupID = parentGroupID

        XCTAssertNil(vm.workspace.selectedTag, "Selecting a group clears the tag selection")
    }

    func testSelectedTagSurvivesAnUnrelatedRebuild() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Selection Rebuild")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Tagged", tags: ["kept"])
            )
        )
        vm.workspace.selectedTag = "kept"

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Unrelated")
            )
        )

        XCTAssertEqual(vm.workspace.selectedTag, "kept")
        XCTAssertNil(
            vm.workspace.selectedGroupID,
            "The root fallback must not snap back while a tag is selected — that would clear it"
        )
    }

    func testSelectedTagClearsWhenItsLastCarrierLosesTheTag() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Selection Vanish")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Only Carrier", tags: ["doomed"])
            )
        )
        let entryID = try XCTUnwrap(vm.visibleRootGroup?.entries.first(where: { $0.title == "Only Carrier" })?.id)
        vm.workspace.selectedTag = "doomed"
        XCTAssertEqual(vm.entries(withTag: "doomed").map(\.id), [entryID])

        try vm.applyEntryEdit(
            .updateEntry(
                entryID: entryID,
                draft: EntryDraftPayload(title: "Only Carrier", tags: ["replacement"])
            )
        )

        XCTAssertNil(vm.workspace.selectedTag, "A tag with no live carrier stops being a valid selection")
        XCTAssertEqual(
            vm.workspace.selectedGroupID,
            vm.visibleRootGroupID,
            "The sidebar falls back to the group tree once the tag selection is gone"
        )
        XCTAssertTrue(vm.entries(withTag: "doomed").isEmpty)
        XCTAssertEqual(vm.entryCount(forTag: "doomed"), 0)
    }

    func testFilteredEntriesEmptyOutWhenTheLastCarrierIsRecycled() async throws {
        let vm = try await makeCreatedViewModel(displayName: "Tag Filter Recycle")
        let parentGroupID = try XCTUnwrap(vm.visibleRootGroupID)

        try vm.applyEntryEdit(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Last Carrier", tags: ["fleeting"])
            )
        )
        let entryID = try XCTUnwrap(vm.visibleRootGroup?.entries.first(where: { $0.title == "Last Carrier" })?.id)
        vm.workspace.selectedTag = "fleeting"
        XCTAssertEqual(vm.entries(withTag: "fleeting").count, 1)

        try vm.deleteEntry(entryID, sendToRecycleBin: true)

        // The tag-filtered screen re-derives on every render, so this is what it
        // shows: an empty list and its own empty state, no crash and no pop.
        XCTAssertTrue(vm.entries(withTag: "fleeting").isEmpty)
        XCTAssertFalse(vm.tagsInDisplayOrder.contains("fleeting"))
        XCTAssertNil(vm.workspace.selectedTag)
    }

    func testLockClearsTheSelectedTag() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        vm.workspace.selectedTag = "anything"
        vm.workspace.navigationPath.append(.tag("anything"))

        vm.lock()

        XCTAssertNil(vm.workspace.selectedTag)
        XCTAssertTrue(vm.workspace.navigationPath.isEmpty, "Pushed tag destinations clear with the rest of the path")
    }

    func testReloadDiscardingDraftClearsTheSelectedTag() async throws {
        let vm = try makeViewModel(
            reloadOperation: { reference, _ in
                DatabaseViewModel.ReloadedDatabase(
                    reference: reference,
                    rootGroup: KPGroup(name: "Reloaded Root", entries: [KPEntry(title: "Reloaded Entry")]),
                    meta: KPMeta(),
                    formatVersion: .kdbx4(minor: 0),
                    sessionKey: SymmetricKey(size: .bits256),
                    openTimeSHA512: Data("reloaded-hash".utf8),
                    binaryPool: BinaryPool(rawFields: [])
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.workspace.selectedTag = "anything"
        vm.workspace.navigationPath.append(.tag("anything"))

        try await vm.reloadDiscardingDraft()

        XCTAssertNil(vm.workspace.selectedTag)
        XCTAssertTrue(vm.workspace.navigationPath.isEmpty)
    }

    func testLockDuringReloadKeepsTheSessionLocked() async throws {
        let gate = InFlightSaveGate()
        let vm = try makeViewModel(reloadOperation: { reference, _ in
            await gate.parkFirstCall()
            return Self.makeReloadedDatabase(reference: reference)
        })
        await vm.unlock(password: fixturePassword)

        let reload = Task { try await vm.reloadDiscardingDraft() }
        do {
            try await gate.firstCallStarted(for: reload)
            vm.lock(manuallyTriggered: true)
            await gate.releaseFirstCall()
            try await reload.value

            XCTAssertState(vm.state, is: .locked)
            XCTAssertNil(vm.rootGroup)
            XCTAssertNil(vm.currentRootGroup)
        } catch {
            await gate.releaseFirstCall()
            _ = await reload.result
            throw error
        }
    }

    func testBackgroundingDuringReloadLocksDespiteTheDiscardedDraft() async throws {
        let savedLockOnBackground = SettingsService.lockOnBackground
        SettingsService.lockOnBackground = true
        defer { SettingsService.lockOnBackground = savedLockOnBackground }

        let gate = InFlightSaveGate()
        let vm = try makeViewModel(reloadOperation: { reference, _ in
            await gate.parkFirstCall()
            return Self.makeReloadedDatabase(reference: reference)
        })
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Discarded Entry")

        let reload = Task { try await vm.reloadDiscardingDraft() }
        do {
            try await gate.firstCallStarted(for: reload)
            vm.handleSceneDidEnterBackground()

            XCTAssertState(vm.state, is: .locked)
            XCTAssertNil(vm.pendingLockRequest)

            await gate.releaseFirstCall()
            try await reload.value

            XCTAssertState(vm.state, is: .locked)
            XCTAssertNil(vm.rootGroup)
            XCTAssertNil(vm.draft)
        } catch {
            await gate.releaseFirstCall()
            _ = await reload.result
            throw error
        }
    }

    func testFailedReloadReopensTheSessionWithItsDraft() async throws {
        let vm = try makeViewModel(reloadOperation: { _, _ in
            throw SaveError.databaseLocationUnavailable
        })
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Kept Entry")

        do {
            try await vm.reloadDiscardingDraft()
            XCTFail("A failed reload must report its error")
        } catch {}

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertTrue(vm.isDirty)
        vm.lockRequest()
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: false, reason: .draft, cause: .system))
    }

    func testReloadFailingAfterLockStaysLockedWithoutAnError() async throws {
        let gate = InFlightSaveGate()
        let vm = try makeViewModel(reloadOperation: { _, _ in
            await gate.parkFirstCall()
            throw SaveError.databaseLocationUnavailable
        })
        await vm.unlock(password: fixturePassword)

        let reload = Task { try await vm.reloadDiscardingDraft() }
        do {
            try await gate.firstCallStarted(for: reload)
            vm.lock(manuallyTriggered: true)
            await gate.releaseFirstCall()
            try await reload.value

            XCTAssertState(vm.state, is: .locked)
            XCTAssertNil(vm.rootGroup)
        } catch {
            await gate.releaseFirstCall()
            _ = await reload.result
            throw error
        }
    }

    nonisolated private static func makeReloadedDatabase(reference: DatabaseReference) -> DatabaseViewModel.ReloadedDatabase {
        DatabaseViewModel.ReloadedDatabase(
            reference: reference,
            rootGroup: KPGroup(name: "Reloaded Root", entries: [KPEntry(title: "Reloaded Entry")]),
            meta: KPMeta(),
            formatVersion: .kdbx4(minor: 0),
            sessionKey: SymmetricKey(size: .bits256),
            openTimeSHA512: Data("reloaded-hash".utf8),
            binaryPool: BinaryPool(rawFields: [])
        )
    }

    // MARK: - Tag inheritance (group tags)
    //
    // These scenarios build KPGroup trees directly and inject them through the
    // reload seam (`makeInjectedViewModel`) rather than going through
    // `updateGroup`, so inheritance is tested against an exact tree shape
    // instead of whatever the editor happens to produce.

    func testGroupTagAppliesToEntriesInsideTheGroup() async throws {
        let alpha = KPEntry(title: "Alpha")
        let outside = KPEntry(title: "Outside")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Projects", tags: ["team"], hasTagsElement: true, entries: [alpha]),
            KPGroup(name: "Plain", entries: [outside]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.entryCount(forTag: "team"), 1)
        XCTAssertEqual(vm.entries(withTag: "team").map(\.id), [alpha.id])
        XCTAssertTrue(
            vm.tagsInDisplayOrder.contains("team"),
            "The slice 02 browser derivations must surface inherited tags with no extra wiring"
        )
        XCTAssertFalse(vm.entries(withTag: "team").map(\.id).contains(outside.id))
    }

    func testNestedGroupsAccumulateAncestorAndOwnTagsOnTheDeepestEntry() async throws {
        let beta = KPEntry(title: "Beta", tags: ["own-tag"], hasTagsElement: true)
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Projects", tags: ["team"], hasTagsElement: true, groups: [
                KPGroup(name: "Client Work", tags: ["billable"], hasTagsElement: true, entries: [beta]),
            ]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        for tag in ["own-tag", "team", "billable"] {
            XCTAssertEqual(vm.entryCount(forTag: tag), 1, "Expected \(tag) to be effective on the nested entry")
            XCTAssertEqual(vm.entries(withTag: tag).map(\.id), [beta.id])
        }
    }

    func testInheritedTagsResolvePerLocationForTheEntryEditor() async throws {
        let beta = KPEntry(title: "Beta", tags: ["own-tag"], hasTagsElement: true)
        let clientWork = KPGroup(name: "Client Work", tags: ["billable"], hasTagsElement: true, entries: [beta])
        let projects = KPGroup(name: "Projects", tags: ["team"], hasTagsElement: true, groups: [clientWork])
        let plain = KPGroup(name: "Plain")
        let root = KPGroup(name: "Root", groups: [projects, plain])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(
            vm.inheritedTags(forGroupID: clientWork.id),
            ["team", "billable"],
            "A new entry here inherits the ancestors' tags root-most first, then the group's own"
        )
        XCTAssertEqual(vm.inheritedTags(forGroupID: projects.id), ["team"])
        XCTAssertEqual(vm.inheritedTags(forGroupID: root.id), [], "An untagged branch grants nothing")
        XCTAssertEqual(vm.inheritedTags(forGroupID: plain.id), [])
        XCTAssertEqual(vm.inheritedTags(forGroupID: UUID()), [], "An unknown group resolves to nothing")

        XCTAssertEqual(
            vm.inheritedTags(forEntryID: beta.id),
            ["team", "billable"],
            "Editing an existing entry resolves the same tags through its parent group"
        )
        XCTAssertFalse(
            vm.inheritedTags(forEntryID: beta.id).contains("own-tag"),
            "The entry's own tags stay in the field, not in the inherited exclusions"
        )
        XCTAssertEqual(vm.inheritedTags(forEntryID: UUID()), [])
    }

    func testDetailTagsSplitTheEntrysOwnTagsFromTheOnesItGetsFromItsGroups() async throws {
        let beta = KPEntry(title: "Beta", tags: ["own-tag"], hasTagsElement: true)
        let untagged = KPEntry(title: "Untagged")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Projects", tags: ["team"], hasTagsElement: true, groups: [
                KPGroup(name: "Client Work", tags: ["billable"], hasTagsElement: true, entries: [beta]),
            ]),
            KPGroup(name: "Plain", entries: [untagged]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        let tags = vm.detailTags(forEntryID: beta.id)
        XCTAssertEqual(tags.own, ["own-tag"], "The entry's own tags come first, in stored order")
        XCTAssertEqual(
            tags.inherited,
            ["team", "billable"],
            "Then the ancestors' tags, root-most first — the tag index's own ordering"
        )
        // The chips the detail screen draws are exactly what the tag browser
        // matched on: neither list may carry a tag the other side lacks.
        for tag in tags.own + tags.inherited {
            XCTAssertEqual(
                vm.entries(withTag: tag).map(\.id),
                [beta.id],
                "Browsing to \(tag) must reach the entry whose detail screen shows it"
            )
        }

        let untaggedTags = vm.detailTags(forEntryID: untagged.id)
        XCTAssertEqual(untaggedTags.own, [])
        XCTAssertEqual(untaggedTags.inherited, [], "An untagged branch grants nothing")

        let unknownTags = vm.detailTags(forEntryID: UUID())
        XCTAssertEqual(unknownTags.own, [])
        XCTAssertEqual(unknownTags.inherited, [])
    }

    func testDetailTagsShowATagSharedWithAnAncestorGroupOnceAsTheEntrysOwn() async throws {
        let entry = KPEntry(title: "Doubly Tagged", tags: ["shared"], hasTagsElement: true)
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Shared Group", tags: ["shared", "team"], hasTagsElement: true, entries: [entry]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        let tags = vm.detailTags(forEntryID: entry.id)
        XCTAssertEqual(tags.own, ["shared"])
        XCTAssertEqual(
            tags.inherited,
            ["team"],
            "A tag on both the entry and its group draws one chip, the entry's own"
        )
    }

    func testInheritedTagSourcesNameTheRootMostGroupCarryingEachTag() async throws {
        let entry = KPEntry(title: "Deploy", tags: ["own", "shared"], hasTagsElement: true)
        let atRoot = KPEntry(title: "At Root")
        let clientWork = KPGroup(name: "Client / Work", tags: ["billable", "team", "shared"], hasTagsElement: true,
                                 entries: [entry])
        let projects = KPGroup(name: "Projects", tags: ["team"], hasTagsElement: true, groups: [clientWork])
        let root = KPGroup(name: "Root", entries: [atRoot], groups: [projects])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.inheritedTagSources(forEntryID: entry.id), [
            DatabaseViewModel.InheritedTagSource(tag: "team", groupID: projects.id, groupName: "Projects"),
            DatabaseViewModel.InheritedTagSource(tag: "billable", groupID: clientWork.id, groupName: "Client / Work"),
        ], "Same order as the inherited chips; a tag the entry owns is not inherited")
        XCTAssertEqual(vm.inheritedTagSources(forEntryID: entry.id).map(\.tag), vm.detailTags(forEntryID: entry.id).inherited)
        XCTAssertEqual(vm.inheritedTagSources(forEntryID: atRoot.id), [])
        XCTAssertEqual(vm.inheritedTagSources(forEntryID: UUID()), [])
        XCTAssertEqual(vm.folderPathComponents(forEntryID: entry.id), ["Projects", "Client / Work"],
                       "A group name holding the separator stays one component")
        XCTAssertEqual(vm.folderPath(forEntryID: entry.id), "Projects / Client / Work")
        XCTAssertNil(vm.folderPathComponents(forEntryID: atRoot.id))
    }

    func testRootGroupTagReachesAllLiveEntries() async throws {
        let atRoot = KPEntry(title: "At Root")
        let nested = KPEntry(title: "Nested")
        let root = KPGroup(
            name: "Root",
            tags: ["global"],
            hasTagsElement: true,
            entries: [atRoot],
            groups: [KPGroup(name: "Child", entries: [nested])]
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(vm.entryCount(forTag: "global"), 2)
        XCTAssertEqual(Set(vm.entries(withTag: "global").map(\.id)), [atRoot.id, nested.id])
    }

    func testGroupAndEntrySharingATagCountTheEntryOnce() async throws {
        let entry = KPEntry(title: "Doubly Tagged", tags: ["shared"], hasTagsElement: true)
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Shared Group", tags: ["shared"], hasTagsElement: true, entries: [entry]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(
            vm.entryCount(forTag: "shared"),
            1,
            "Effective tags are exact-string deduped, so own + inherited copies of one tag count once"
        )
        XCTAssertEqual(vm.entries(withTag: "shared").map(\.id), [entry.id])
    }

    func testCaseVariantGroupAndEntryTagsStayDistinct() async throws {
        let entry = KPEntry(title: "Cased", tags: ["work"], hasTagsElement: true)
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Work Group", tags: ["Work"], hasTagsElement: true, entries: [entry]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertEqual(Set(vm.allTags), ["work", "Work"], "Tag identity is exact-string; case variants stay apart")
        XCTAssertEqual(vm.entryCount(forTag: "work"), 1)
        XCTAssertEqual(vm.entryCount(forTag: "Work"), 1)
    }

    func testRecycledEntriesUnderATaggedGroupStayExcluded() async throws {
        let binID = UUID()
        let doomed = KPEntry(title: "Doomed", tags: ["doomed-own"], hasTagsElement: true)
        let survivor = KPEntry(title: "Survivor")
        let root = KPGroup(
            name: "Root",
            groups: [
                KPGroup(name: "Live", entries: [survivor]),
                KPGroup(id: binID, name: "Recycle Bin", groups: [
                    KPGroup(name: "Old Projects", tags: ["archived"], hasTagsElement: true, entries: [doomed]),
                ]),
            ],
            recycleBinUUID: binID
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertTrue(vm.isEntryInRecycleBin(entryID: doomed.id))
        XCTAssertFalse(vm.allTags.contains("archived"), "A tagged group inside the bin must not surface its tag")
        XCTAssertFalse(vm.allTags.contains("doomed-own"))
        XCTAssertEqual(vm.entryCount(forTag: "archived"), 0)
        XCTAssertTrue(vm.entries(withTag: "archived").isEmpty)

        vm.searchText = "archived"
        XCTAssertTrue(vm.searchResults.isEmpty)
    }

    func testRecycleBinGroupsOwnTagsNeverSurface() async throws {
        let binID = UUID()
        let recycled = KPEntry(title: "Recycled")
        let live = KPEntry(title: "Live Entry")
        let root = KPGroup(
            name: "Root",
            entries: [live],
            groups: [
                KPGroup(id: binID, name: "Recycle Bin", tags: ["bin-tag"], hasTagsElement: true, entries: [recycled]),
            ],
            recycleBinUUID: binID
        )
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertFalse(
            vm.allTags.contains("bin-tag"),
            "The bin group's own tags accumulate only into its excluded subtree and must never reach the index"
        )
        XCTAssertEqual(vm.entryCount(forTag: "bin-tag"), 0)

        vm.searchText = "bin-tag"
        XCTAssertTrue(vm.searchResults.isEmpty, "The live entry must not inherit the bin group's tag either")
    }

    func testSearchFindsAnEntryViaAncestorGroupTag() async throws {
        let tagged = KPEntry(title: "Bank")
        let untagged = KPEntry(title: "Untagged")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Trips", tags: ["Réunion Trip"], hasTagsElement: true, entries: [tagged]),
            KPGroup(name: "Plain", entries: [untagged]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        // Folded like every other searchable field: case- and
        // diacritic-insensitive, full text and partial.
        for query in ["Réunion Trip", "reunion trip", "RÉUN", "trip"] {
            vm.searchText = query
            XCTAssertEqual(
                vm.searchResults.map(\.title),
                ["Bank"],
                "Expected the ancestor group's tag to match query \"\(query)\""
            )
        }
    }

    func testHistoryOnlyTagUnderATaggedGroupStillFindsNothing() async throws {
        let snapshot = KPEntry(title: "Historic", tags: ["retired"], hasTagsElement: true)
        let live = KPEntry(title: "Historic", tags: ["current"], hasTagsElement: true, history: [snapshot])
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Projects", tags: ["team"], hasTagsElement: true, entries: [live]),
        ])
        let vm = try await makeInjectedViewModel(rootGroup: root)

        XCTAssertFalse(vm.allTags.contains("retired"), "History snapshots stay out of the index entirely")
        vm.searchText = "retired"
        XCTAssertTrue(vm.searchResults.isEmpty)

        vm.searchText = "team"
        XCTAssertEqual(vm.searchResults.map(\.id), [live.id])
        vm.searchText = "current"
        XCTAssertEqual(vm.searchResults.map(\.id), [live.id])
    }

    func testWhitespaceOnlySearchQueryIsTreatedAsEmpty() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        XCTAssertTrue(vm.isSearchQueryEmpty)

        vm.searchText = "   \n"
        XCTAssertTrue(vm.isSearchQueryEmpty)
        XCTAssertTrue(vm.searchResults.isEmpty)

        vm.searchText = "a"
        XCTAssertFalse(vm.isSearchQueryEmpty)
    }

    func testLockClearsSensitiveAndNavigationState() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        guard case .unlocked = vm.state else {
            return XCTFail("Expected unlocked state before locking")
        }
        XCTAssertNotNil(vm.rootGroup)

        vm.searchText = "query"
        vm.workspace.navigationPath.append(.entry(UUID()))

        vm.lock()

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.rootGroup)
        XCTAssertEqual(vm.searchText, "")
        XCTAssertTrue(vm.workspace.navigationPath.isEmpty)
    }

    func testInterleavedSavesKeepTwoOpenDatabasesIndependent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = KDBXTestFixture.test
        let bytes = try fixture.data(in: Bundle(for: Self.self))
        var sessions: [DatabaseViewModel] = []
        let store = DatabaseSessionStore()
        defer { sessions.forEach { $0.lock() } }
        for name in ["A", "B"] {
            let url = directory.appendingPathComponent("\(name).kdbx")
            try bytes.write(to: url)
            let reference = try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: false)
            let session = try makeViewModel(reference: reference)
            await session.unlock(password: fixture.password)
            XCTAssertEqual(session.state, .unlocked)
            store.adopt(session)
            sessions.append(session)
        }
        sessions[1].draft = try makeDirtyDraft(from: sessions[1], entryTitle: "B pending")

        for index in [0, 1, 0, 1] {
            let edited = sessions[index]
            let other = sessions[1 - index]
            let otherRoot = try XCTUnwrap(other.rootGroup)
            let otherDraft = other.draft
            let otherDraftRoot = otherDraft?.rootGroup.deepCopy()
            let otherDirty = other.isDirty
            let otherHash = other.openTimeSHA512
            let otherURL = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: other.databaseReference))
            let otherBytes = try Data(contentsOf: otherURL)
            let otherBackups = DatabaseListStore.recentBackups(for: other.databaseReference)
            let otherBackupBytes = try otherBackups.map { try Data(contentsOf: $0) }
            let otherKey = try XCTUnwrap(other.sessionKey)
            let baseline = otherRoot.deepCopy()
            let title = "Only \(index): \(UUID().uuidString)"
            try edited.applyEntryEdit(.createEntry(
                parentGroupID: XCTUnwrap(edited.visibleRootGroupID),
                draft: EntryDraftPayload(title: title, password: "secret")
            ))
            XCTAssertTrue(edited.isDirty)
            try await edited.save()

            XCTAssertNil(edited.saveConflict)
            XCTAssertNil(edited.draft)
            XCTAssertFalse(edited.isDirty)
            let savedURL = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: edited.databaseReference))
            let savedBytes = try Data(contentsOf: savedURL)
            XCTAssertEqual(edited.openTimeSHA512, FileDigest.sha512(savedBytes))
            let saved = try KDBXParser.parseWithMeta(
                data: savedBytes, password: fixture.password, sessionKey: XCTUnwrap(edited.sessionKey)
            )
            XCTAssertTrue(saved.rootGroup.allEntries.contains { $0.title == title })
            XCTAssertFalse(other.rootGroup?.allEntries.contains { $0.title == title } ?? true)
            XCTAssertTrue(other.rootGroup === otherRoot)
            try KDBXTreeAssertions.assertGroupsEqual(otherRoot, baseline, sessionKey: otherKey)
            XCTAssertEqual(other.draft?.pendingEdits, otherDraft?.pendingEdits)
            if let otherDraftRoot {
                try KDBXTreeAssertions.assertGroupsEqual(
                    XCTUnwrap(other.draft?.rootGroup), otherDraftRoot, sessionKey: otherKey
                )
            }
            XCTAssertEqual(other.isDirty, otherDirty)
            XCTAssertEqual(other.openTimeSHA512, otherHash)
            XCTAssertEqual(try Data(contentsOf: otherURL), otherBytes)
            XCTAssertEqual(DatabaseListStore.recentBackups(for: other.databaseReference), otherBackups)
            XCTAssertEqual(try otherBackups.map { try Data(contentsOf: $0) }, otherBackupBytes)
        }
    }

    func testSaveOnCleanDraftIsNoOp() async throws {
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        let originalHash = vm.openTimeSHA512
        vm.draft = try makeCleanDraft(from: vm)

        try await vm.save()

        XCTAssertFalse(localSaverCalls.didCall)
        XCTAssertEqual(vm.openTimeSHA512, originalHash)
        XCTAssertNotNil(vm.draft)
    }

    func testSaveOnDirtyDraftReplacesRootClearsDraft() async throws {
        let savedHash = Data("saved-hash".utf8)
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .saved(newSHA512: savedHash)
            }
        )

        await vm.unlock(password: fixturePassword)
        let dirtyDraft = try makeDirtyDraft(from: vm, entryTitle: "Saved Entry")
        let expectedTitles = dirtyDraft.rootGroup.allEntries.map(\.title).sorted()
        vm.draft = dirtyDraft

        try await vm.save()

        XCTAssertEqual(vm.rootGroup?.allEntries.map(\.title).sorted(), expectedTitles)
        XCTAssertNil(vm.draft)
        XCTAssertEqual(vm.openTimeSHA512, savedHash)
    }

    func testSaveRepopulatesCredentialStoreAfterSuccessfulSave() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .saved(newSHA512: Data("saved-hash".utf8))
            }
        )
        let refreshExpectation = expectation(description: "Credential store repopulated after save")
        var populateCallCount = 0
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            populateCallCount += 1
            if populateCallCount == 2 {
                refreshExpectation.fulfill()
            }
        }

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Saved Entry")

        try await vm.save()

        await fulfillment(of: [refreshExpectation], timeout: 30)
        XCTAssertEqual(populateCallCount, 2)
    }

    func testSaveOnConflictSetsSaveConflictDoesNotClearDraft() async throws {
        let remoteData = Data("remote".utf8)
        let remoteHash = FileDigest.sha512(remoteData)
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: remoteHash, remoteData: remoteData)
            }
        )

        await vm.unlock(password: fixturePassword)
        let dirtyDraft = try makeDirtyDraft(from: vm, entryTitle: "Conflicted Entry")
        vm.draft = dirtyDraft

        try await vm.save()

        XCTAssertEqual(
            vm.saveConflict,
            SaveConflict(remoteSHA512: remoteHash, remoteData: remoteData)
        )
        XCTAssertNotNil(vm.draft)
    }

    // MARK: - Merge Changes

    func testMergeAndSaveLocalGatesOnConflictBytesNotOpenTimeHash() async throws {
        let remoteData = try makeRemoteVariantData { visibleRoot in
            visibleRoot.entries.append(KPEntry(title: "Remote Only Entry"))
        }
        let remoteHash = FileDigest.sha512(remoteData)
        let mergedHash = FileDigest.sha512(Data("merged".utf8))
        let recorder = MergeSaveRecorder(results: [
            .conflict(remoteSHA512: remoteHash, remoteData: remoteData),
            .saved(newSHA512: mergedHash),
        ])
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, openTimeSHA512, reconciledRemoteSHA512, _, _ in
                recorder.record(
                    openTimeSHA512: openTimeSHA512,
                    reconciledRemoteSHA512: reconciledRemoteSHA512,
                    expectedRev: nil,
                    rootGroup: draft.rootGroup
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        let openTimeSHA512 = try XCTUnwrap(vm.openTimeSHA512)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Local Only Entry")
        try await vm.save()
        XCTAssertNotNil(vm.saveConflict)

        try await vm.mergeAndSave()

        let calls = recorder.recordedCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertNil(calls[0].reconciledRemoteSHA512)
        XCTAssertEqual(calls[1].openTimeSHA512, openTimeSHA512)
        XCTAssertEqual(
            calls[1].reconciledRemoteSHA512,
            remoteHash,
            "The merge save must be gated on the bytes it merged, not the stale open-time state."
        )

        let savedTitles = allEntryTitles(in: calls[1].rootGroup)
        XCTAssertTrue(savedTitles.contains("Local Only Entry"))
        XCTAssertTrue(savedTitles.contains("Remote Only Entry"))

        XCTAssertNil(vm.saveConflict)
        XCTAssertNil(vm.mergeFailure)
        XCTAssertNil(vm.draft)
        XCTAssertEqual(vm.openTimeSHA512, mergedHash)
        XCTAssertNotNil(vm.mergeSummaryMessage)
        XCTAssertTrue(allEntryTitles(in: try XCTUnwrap(vm.rootGroup)).contains("Remote Only Entry"))
    }

    func testMergeAndSaveLocalIgnoresItsOwnAdmissionWhileWriting() async throws {
        let remoteData = try makeRemoteVariantData { $0.entries.append(KPEntry(title: "Remote Only Entry")) }
        let remoteHash = FileDigest.sha512(remoteData)
        let fixture = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        let probe = MergeAdmissionProbe()
        defer { PendingLocalSaveStore.clearAll() }
        let vm = try makeViewModel(localSaveOperation: { _, reference, _, _, _, _, _ in
            guard await probe.nextCall() > 1 else { return .conflict(remoteSHA512: remoteHash, remoteData: remoteData) }
            // The real write leaves the store non-idle and posts didChange, which the alert answers with a refresh.
            _ = try PendingLocalSaveStore.prepareSource(fixture, for: reference.id, baseCacheSHA512: FileDigest.sha512(fixture))
            let flipped = await probe.refreshFlipsToRecovery()
            PendingLocalSaveStore.clearAll()
            XCTAssertFalse(flipped, "The merge's own write must not turn its conflict into pending recovery")
            return .saved(newSHA512: Data("merged".utf8))
        })
        probe.viewModel = vm

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Local Only Entry")
        try await vm.save()
        XCTAssertEqual(vm.saveConflict?.requiresLocalRecovery, false)

        try await vm.mergeAndSave()

        XCTAssertEqual(probe.calls, 2)
        XCTAssertNil(vm.saveConflict)
        XCTAssertNotNil(vm.mergeSummaryMessage)
    }

    func testMergeAndSaveCloudGatesOnConflictBytesAndKeepsRecordedRevision() async throws {
        let remoteData = try makeRemoteVariantData { $0.entries.append(KPEntry(title: "Cloud Remote Entry")) }
        let remoteHash = FileDigest.sha512(remoteData)
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let fixtureData = try Data(contentsOf: fixtureURL())
        try DatabaseListStore.cacheDatabaseCopy(fixtureData, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let calls = RekeyedKeyCapture()
        let transport = CloudJournalTransport(remote: remoteData, revision: "rev-B",
            response: .init(modifiedDate: .now, contentHash: nil, size: 0, rev: "rev-C"))
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = { _ in try transport.metadata(byteCount: remoteData.count) }
        environment.downloadRemoteData = { _ in transport.download(fallback: remoteData) }
        environment.upload = { _, bytes, rev, _ in try await transport.upload(bytes, revision: rev) }
        environment.revisionIdentifiesContent = { _, _ in false }
        let saver = environment
        let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: cacheURL, data: fixtureData, status: .current)
        }, cloudSaveOperation: { draft, reference, key, sha, remoteSHA, rev, newKey, settings in
            calls.record(oldKey: key, newKey: newKey, expectedRev: rev)
            return try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: remoteSHA, expectedRev: rev,
                kdfPolicy: .mainApp, newCompositeKey: newKey, encryptionSettings: settings, environment: saver)
        })
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Cloud Local Entry")
        try remoteData.write(to: cacheURL, options: .atomic)
        try await vm.save()
        XCTAssertNotNil(vm.saveConflict)
        XCTAssertEqual(try Data(contentsOf: cacheURL), remoteData)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        try await vm.mergeAndSave()
        let mergedBytes = try Data(contentsOf: cacheURL)
        let marker = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(calls.expectedRev, "rev-A")
        XCTAssertNil(marker.marker.expectedRev)
        XCTAssertEqual(marker.marker.remoteBaseSHA512, remoteHash)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(marker), mergedBytes)
        XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(mergedBytes))
        let parsed = try KDBXParser.parse(data: mergedBytes, password: fixturePassword, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertTrue(parsed.allEntries.contains { $0.title == "Cloud Local Entry" })
        XCTAssertTrue(parsed.allEntries.contains { $0.title == "Cloud Remote Entry" })
        XCTAssertNil(vm.saveConflict)
        guard case .saved? = try await CloudDatabaseSaver.deliver(marker, reference: vm.databaseReference, environment: saver) else {
            return XCTFail("Merged bytes must deliver")
        }
        XCTAssertEqual(transport.effects.uploads.count, 1)
        XCTAssertEqual(transport.effects.uploads.first?.bytes, mergedBytes)
        XCTAssertEqual(transport.effects.uploads.first?.revision, "rev-B")
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(DatabaseListStore.databases.first { $0.id == reference.id }?.expectedCloudRevision, "rev-C")
    }

    // MARK: - Merging a conflicted AutoFill upload (#149)

    func testARefusedPendingMergeNamesTheBackupInsteadOfExportCopy() throws {
        let backupURL = URL(fileURLWithPath: "/backups/20260924-080000-000000.kdbx")
        let backupDate = try XCTUnwrap(DatabaseExportService.backupDate(fromFilename: backupURL.lastPathComponent))
        #if os(macOS)
        let currentCopyAction = "Export Copy"
        #else
        let currentCopyAction = "use Share"
        #endif

        for failure in [
            PendingUploadMergeFailure.changeUnreadable(.backup(backupURL)),
            .attachmentsDiverged(.backup(backupURL)),
        ] {
            // Once the database has been opened the cache is the cloud copy,
            // so exporting it would hand over the version without the change.
            XCTAssertFalse(failure.message.contains(currentCopyAction), "\(failure)")
            XCTAssertTrue(failure.message.contains(backupDate.formatted(.dateTime)), "\(failure)")
        }
        XCTAssertTrue(PendingUploadMergeFailure.changeUnreadable(.cache).message.contains(currentCopyAction))
        XCTAssertTrue(PendingUploadMergeFailure.attachmentsDiverged(.cache).message.contains(currentCopyAction))
    }

    func testMergeAndSaveDeclinedOnDivergedAttachmentPoolKeepsConflictOptions() async throws {
        let remoteData = try makeRemoteVariantData(
            binaryPoolFields: [Data([0x00]) + Data("attachment-bytes".utf8)]
        ) { visibleRoot in
            var entry = KPEntry(title: "Remote Entry With Attachment")
            entry.attachments = [KPAttachment(name: "note.txt", ref: 0)]
            visibleRoot.entries.append(entry)
        }
        let remoteHash = FileDigest.sha512(remoteData)
        let recorder = MergeSaveRecorder(results: [
            .conflict(remoteSHA512: remoteHash, remoteData: remoteData),
        ])
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, openTimeSHA512, reconciledRemoteSHA512, _, _ in
                recorder.record(
                    openTimeSHA512: openTimeSHA512,
                    reconciledRemoteSHA512: reconciledRemoteSHA512,
                    expectedRev: nil,
                    rootGroup: draft.rootGroup
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Declined Merge Entry")
        try await vm.save()

        try await vm.mergeAndSave()

        XCTAssertEqual(vm.mergeFailure, .attachmentsDiverged)
        XCTAssertEqual(recorder.recordedCalls.count, 1, "A declined merge must not write.")
        XCTAssertEqual(vm.saveConflict, SaveConflict(remoteSHA512: remoteHash, remoteData: remoteData))
        XCTAssertNotNil(vm.draft)
        XCTAssertNil(vm.mergeSummaryMessage)
    }

    func testAddedAttachmentOpensBeforeSaveAndSavesWithThePool() async throws {
        let pools = DraftPoolRecorder()
        let savedHash = FileDigest.sha512(Data("saved".utf8))
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, _, _, _, _ in
                pools.record(draft.binaryPoolFields)
                return .saved(newSHA512: savedHash)
            }
        )
        await vm.unlock(password: fixturePassword)
        let openedPool = try XCTUnwrap(vm.binaryPool).rawFields
        let entry = try XCTUnwrap(vm.currentRootGroup?.allEntries.first)
        let bytes = Data("attached-bytes".utf8)

        try vm.applyEntryEdit(.updateEntry(
            entryID: entry.id,
            draft: EntryDraftPayload(
                title: entry.title,
                password: "pw",
                attachments: [.new(name: "attached.txt", data: bytes)]
            )
        ))
        let attachment = try XCTUnwrap(vm.entry(withID: entry.id)?.attachments.last)
        XCTAssertEqual(attachment.name, "attached.txt")
        let unsavedData = await vm.attachmentData(for: attachment)
        XCTAssertEqual(unsavedData, bytes, "An attachment in an unsaved edit must already open.")
        XCTAssertEqual(vm.attachmentByteCount(for: attachment), bytes.count)

        try await vm.save()

        let appended: Data = Data([0x01]) + bytes
        let expectedPool = openedPool + [appended]
        XCTAssertEqual(pools.recorded, [expectedPool])
        XCTAssertNil(vm.draft)
        XCTAssertEqual(vm.binaryPool?.rawFields, expectedPool)
        let savedData = await vm.attachmentData(for: attachment)
        XCTAssertEqual(savedData, bytes)
    }

    func testMergeAndSaveKeepsAnAttachmentTheUnsavedEditAdded() async throws {
        let remoteData = try makeRemoteVariantData { visibleRoot in
            visibleRoot.entries.append(KPEntry(title: "Remote Only Entry"))
        }
        let remoteHash = FileDigest.sha512(remoteData)
        let recorder = MergeSaveRecorder(results: [
            .conflict(remoteSHA512: remoteHash, remoteData: remoteData),
            .saved(newSHA512: FileDigest.sha512(Data("merged".utf8))),
        ])
        let pools = DraftPoolRecorder()
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, openTimeSHA512, reconciledRemoteSHA512, _, _ in
                pools.record(draft.binaryPoolFields)
                return recorder.record(
                    openTimeSHA512: openTimeSHA512,
                    reconciledRemoteSHA512: reconciledRemoteSHA512,
                    expectedRev: nil,
                    rootGroup: draft.rootGroup
                )
            }
        )
        await vm.unlock(password: fixturePassword)
        let openedPool = try XCTUnwrap(vm.binaryPool).rawFields
        let entry = try XCTUnwrap(vm.currentRootGroup?.allEntries.first)
        let bytes = Data("merged-attachment".utf8)
        try vm.applyEntryEdit(.updateEntry(
            entryID: entry.id,
            draft: EntryDraftPayload(
                title: entry.title,
                password: "pw",
                attachments: [.new(name: "local.txt", data: bytes)]
            )
        ))
        try await vm.save()
        XCTAssertNotNil(vm.saveConflict)

        try await vm.mergeAndSave()

        // The remote still has the pool the session opened, so the refs it
        // brings mean the same bytes in the draft's pool, which only appended.
        XCTAssertNil(vm.mergeFailure)
        let appended: Data = Data([0x01]) + bytes
        let expectedPool = openedPool + [appended]
        XCTAssertEqual(pools.recorded.last, expectedPool)
        let calls = recorder.recordedCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(allEntryTitles(in: calls[1].rootGroup).contains("Remote Only Entry"))
        let mergedEntry = try XCTUnwrap(calls[1].rootGroup.allEntries.first { $0.id == entry.id })
        XCTAssertEqual(mergedEntry.attachments.map(\.name), ["local.txt"])
        XCTAssertEqual(vm.binaryPool?.rawFields, expectedPool)
        let attachment = try XCTUnwrap(vm.entry(withID: entry.id)?.attachments.first)
        let mergedData = await vm.attachmentData(for: attachment)
        XCTAssertEqual(mergedData, bytes)
    }

    func testMergeAndSaveWithUnreadableRemoteKeepsConflictOptions() async throws {
        let remoteData = Data("not-a-kdbx-file".utf8)
        let remoteHash = FileDigest.sha512(remoteData)
        let recorder = MergeSaveRecorder(results: [
            .conflict(remoteSHA512: remoteHash, remoteData: remoteData),
        ])
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, openTimeSHA512, reconciledRemoteSHA512, _, _ in
                recorder.record(
                    openTimeSHA512: openTimeSHA512,
                    reconciledRemoteSHA512: reconciledRemoteSHA512,
                    expectedRev: nil,
                    rootGroup: draft.rootGroup
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unreadable Remote Entry")
        try await vm.save()

        try await vm.mergeAndSave()

        XCTAssertEqual(vm.mergeFailure, .remoteUnreadable)
        XCTAssertEqual(recorder.recordedCalls.count, 1)
        XCTAssertEqual(vm.saveConflict, SaveConflict(remoteSHA512: remoteHash, remoteData: remoteData))
        XCTAssertNotNil(vm.draft)
    }

    func testMergeAndSaveWithNothingNewFromRemoteStillWritesLocalChanges() async throws {
        // The conflicting file is byte-identical in content to what the
        // session opened, so the merge adds nothing — but the user's unsaved
        // edits still have to reach storage.
        let remoteData = try makeRemoteVariantData { _ in }
        let remoteHash = FileDigest.sha512(remoteData)
        let mergedHash = FileDigest.sha512(Data("no-op-merged".utf8))
        let recorder = MergeSaveRecorder(results: [
            .conflict(remoteSHA512: remoteHash, remoteData: remoteData),
            .saved(newSHA512: mergedHash),
        ])
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, openTimeSHA512, reconciledRemoteSHA512, _, _ in
                recorder.record(
                    openTimeSHA512: openTimeSHA512,
                    reconciledRemoteSHA512: reconciledRemoteSHA512,
                    expectedRev: nil,
                    rootGroup: draft.rootGroup
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unmatched Local Entry")
        try await vm.save()

        try await vm.mergeAndSave()

        let calls = recorder.recordedCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(allEntryTitles(in: calls[1].rootGroup).contains("Unmatched Local Entry"))
        XCTAssertNil(vm.saveConflict)
        XCTAssertNil(vm.mergeFailure)
        XCTAssertEqual(vm.openTimeSHA512, mergedHash)
        XCTAssertEqual(
            vm.mergeSummaryMessage,
            String(localized: "The other copy had no new changes to add. Your changes were saved.")
        )
    }

    func testMergeAndSaveResurfacesFresherConflictWithoutRetrying() async throws {
        let remoteData = try makeRemoteVariantData { visibleRoot in
            visibleRoot.entries.append(KPEntry(title: "First Remote Entry"))
        }
        let remoteHash = FileDigest.sha512(remoteData)
        let fresherData = Data("even-newer-remote".utf8)
        let fresherHash = FileDigest.sha512(fresherData)
        let recorder = MergeSaveRecorder(results: [
            .conflict(remoteSHA512: remoteHash, remoteData: remoteData),
            .conflict(remoteSHA512: fresherHash, remoteData: fresherData),
        ])
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, openTimeSHA512, reconciledRemoteSHA512, _, _ in
                recorder.record(
                    openTimeSHA512: openTimeSHA512,
                    reconciledRemoteSHA512: reconciledRemoteSHA512,
                    expectedRev: nil,
                    rootGroup: draft.rootGroup
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Re-conflicted Entry")
        try await vm.save()

        try await vm.mergeAndSave()

        XCTAssertEqual(
            recorder.recordedCalls.count,
            2,
            "One merge attempt per invocation — the retry has to come from the user."
        )
        XCTAssertEqual(
            vm.saveConflict,
            SaveConflict(remoteSHA512: fresherHash, remoteData: fresherData)
        )
        XCTAssertNotNil(vm.draft)
        XCTAssertNil(vm.mergeFailure)
        XCTAssertNil(vm.mergeSummaryMessage)
    }

    func testMergeAndSaveWithoutConflictReportsUnavailableAndWritesNothing() async throws {
        let saverCalls = CallTracker()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                saverCalls.recordCall()
                return .saved(newSHA512: Data("unexpected".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)

        try await vm.mergeAndSave()

        XCTAssertEqual(vm.mergeFailure, .sessionUnavailable)
        XCTAssertFalse(saverCalls.didCall)
    }

    func testSaveWhenReadOnlyThrowsDatabaseIsReadOnlyDoesNotEncrypt() async throws {
        var reference = try makeReference()
        reference.isReadOnly = true
        DatabaseListStore.testUpsert(reference)

        let localSaverCalls = CallTracker()
        let vm = DatabaseViewModel(
            databaseReference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Read Only Entry")

        do {
            try await vm.save()
            XCTFail("Expected save to throw when the database is read-only.")
        } catch let error as SaveError {
            XCTAssertEqual(error, .databaseIsReadOnly)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertFalse(localSaverCalls.didCall)
    }

    func testSaveLegacyKDBX31ThrowsDatabaseIsReadOnlyBeforeSaveOperation() async throws {
        let localSaverCalls = CallTracker()
        let reference = try TestDatabaseSupport.makeReference(for: legacyFixtureURL())
        let vm = try makeViewModel(
            reference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Legacy Edit")

        do {
            try await vm.save()
            XCTFail("Expected legacy KDBX3 save to stay read-only.")
        } catch let error as SaveError {
            XCTAssertEqual(error, .databaseIsReadOnly)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertFalse(localSaverCalls.didCall)
    }

    func testSaveWriteScopeMissingOnCloudDatabaseThrowsTypedError() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        let fixtureData = try Data(contentsOf: fixtureURL())
        let vm = try makeViewModel(
            reference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: fixtureData,
                    status: .current
                )
            },
            cloudSaveOperation: { _, _, _, _, _, _, _, _ in
                throw CloudProviderError.writeScopeRequired
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Cloud Save Entry")

        do {
            try await vm.save()
            XCTFail("Expected cloud save to surface a typed write-scope error.")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .writeScopeRequired)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertNotNil(vm.draft)
    }

    func testSaveAsConflictCopyLocalWritesSiblingFileClearsConflict() async throws {
        let conflictBytes = Data("conflict-copy".utf8)
        let fixedDate = Date(timeIntervalSince1970: 1_775_603_700)
        let recorder = ConflictCopyRecorder()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
            },
            conflictCopyEncryptionOperation: { _, _, _ in
                conflictBytes
            },
            localConflictCopyOperation: { _, filename, bytes in
                await recorder.record(filename: filename, bytes: bytes)
            },
            conflictCopyDateProvider: { fixedDate }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Conflict Copy Entry")
        try await vm.save()

        try await vm.saveAsConflictCopy()

        let recordedCall = await recorder.firstCall()
        let call = try XCTUnwrap(recordedCall)
        XCTAssertEqual(
            call.filename,
            expectedConflictFilename(originalFilename: "test.kdbx", date: fixedDate)
        )
        XCTAssertEqual(call.bytes, conflictBytes)
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
    }

    func testMergeAndSaveRefusesARemoteRefIntoAFileTheUnsavedEditAdded() async throws {
        // The remote keeps the opened (empty) pool but carries a dangling ref
        // 0, the index the unsaved edit's file took in the draft's pool.
        let remoteData = try makeRemoteVariantData { visibleRoot in
            var entry = KPEntry(title: "Remote Entry With Missing Attachment")
            entry.attachments = [KPAttachment(name: "missing.txt", ref: 0)]
            visibleRoot.entries.append(entry)
        }
        let remoteHash = FileDigest.sha512(remoteData)
        let recorder = MergeSaveRecorder(results: [
            .conflict(remoteSHA512: remoteHash, remoteData: remoteData),
            .saved(newSHA512: FileDigest.sha512(Data("merged".utf8))),
        ])
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, openTimeSHA512, reconciledRemoteSHA512, _, _ in
                recorder.record(
                    openTimeSHA512: openTimeSHA512,
                    reconciledRemoteSHA512: reconciledRemoteSHA512,
                    expectedRev: nil,
                    rootGroup: draft.rootGroup
                )
            }
        )
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.binaryPool?.rawFields.count, 0, "Fixture precondition: the opened database has no attachments")
        try addUnsavedAttachment(in: vm, name: "local.txt", bytes: Data("local-bytes".utf8))
        try await vm.save()
        XCTAssertNotNil(vm.saveConflict)

        try await vm.mergeAndSave()

        XCTAssertEqual(vm.mergeFailure, .attachmentsDiverged)
        XCTAssertEqual(recorder.recordedCalls.count, 1, "A declined merge must not write.")
        XCTAssertNotNil(vm.saveConflict)
        XCTAssertNotNil(vm.draft)
    }

    private func addUnsavedAttachment(in vm: DatabaseViewModel, name: String, bytes: Data) throws {
        let entry = try XCTUnwrap(vm.currentRootGroup?.allEntries.first)
        try vm.applyEntryEdit(.updateEntry(
            entryID: entry.id,
            draft: EntryDraftPayload(title: entry.title, password: "pw", attachments: [.new(name: name, data: bytes)])
        ))
    }

    func testSaveAsConflictCopyWritesThePoolTheDraftsAttachmentsPointInto() async throws {
        // The remote's pool holds different bytes at the index the local
        // attachment uses, so writing the draft over the remote's pool would
        // hand the copy's attachment the remote's bytes.
        let remoteData = try makeRemoteVariantData(
            binaryPoolFields: [Data([0x00]) + Data("remote-only-bytes".utf8)]
        ) { visibleRoot in
            var entry = KPEntry(title: "Remote Entry With Attachment")
            entry.attachments = [KPAttachment(name: "remote.txt", ref: 0)]
            visibleRoot.entries.append(entry)
        }
        let recorder = ConflictCopyRecorder()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: FileDigest.sha512(remoteData), remoteData: remoteData)
            },
            localConflictCopyOperation: { _, filename, bytes in
                await recorder.record(filename: filename, bytes: bytes)
            }
        )
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.binaryPool?.rawFields.count, 0, "Fixture precondition: the opened database has no attachments")
        let entry = try XCTUnwrap(vm.currentRootGroup?.allEntries.first)
        try vm.applyEntryEdit(.updateEntry(
            entryID: entry.id,
            draft: EntryDraftPayload(
                title: entry.title,
                password: "pw",
                attachments: [.new(name: "local.txt", data: Data("local-bytes".utf8))]
            )
        ))
        try await vm.save()
        XCTAssertNotNil(vm.saveConflict)

        try await vm.saveAsConflictCopy()

        let recordedCall = await recorder.firstCall()
        let copy = try KDBXParser.parseWithMetaAndHeader(
            data: try XCTUnwrap(recordedCall).bytes,
            compositeKey: try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil),
            sessionKey: SymmetricKey(size: .bits256)
        )
        let copiedEntry = try XCTUnwrap(copy.rootGroup.allEntries.first { $0.id == entry.id })
        let attachment = try XCTUnwrap(copiedEntry.attachments.first)
        XCTAssertEqual(attachment.name, "local.txt")
        let pool = BinaryPool(rawFields: copy.header.innerHeaderBinaryFields)
        XCTAssertEqual(pool[attachment.ref]?.data, Data("local-bytes".utf8))
    }

    func testSaveAsConflictCopyCloudUploadsSuffixedFileClearsConflict() async throws {
        let conflictBytes = Data("cloud-conflict-copy".utf8)
        let fixedDate = Date(timeIntervalSince1970: 1_775_603_700)
        let recorder = ConflictCopyRecorder()
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let fixtureData = try Data(contentsOf: fixtureURL())
        let vm = try makeViewModel(
            reference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: fixtureData,
                    status: .current
                )
            },
            cloudSaveOperation: { _, _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
            },
            conflictCopyEncryptionOperation: { _, _, _ in
                conflictBytes
            },
            cloudConflictCopyOperation: { _, fileID, bytes, _ in
                await recorder.record(filename: fileID, bytes: bytes)
            },
            conflictCopyDateProvider: { fixedDate }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Cloud Conflict Copy Entry")
        try await vm.save()

        try await vm.saveAsConflictCopy()

        let recordedCall = await recorder.firstCall()
        let call = try XCTUnwrap(recordedCall)
        XCTAssertEqual(
            call.filename,
            "/Vaults/\(expectedConflictFilename(originalFilename: "vault.kdbx", date: fixedDate))"
        )
        XCTAssertEqual(call.bytes, conflictBytes)
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
    }

    func testSaveAsConflictCopyRetriesNumberedNameAfterProvenConflict() async throws {
        let bytes = Data("encrypted conflict copy".utf8)
        let fixedDate = Date(timeIntervalSince1970: 1_775_603_700)
        let recorder = ConflictCopyRecorder()
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let fixtureData = try Data(contentsOf: fixtureURL())
        let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: DatabaseListStore.cacheLocation(for: reference), data: fixtureData, status: .current)
        }, cloudSaveOperation: { _, _, _, _, _, _, _, _ in
            .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
        }, conflictCopyEncryptionOperation: { _, _, _ in bytes }, cloudConflictCopyOperation: { _, fileID, payload, batchID in
            if await recorder.recordAndIsFirst(filename: fileID, bytes: payload, batchID: batchID) { throw CloudProviderError.conflict(remoteRev: nil) }
        }, conflictCopyDateProvider: { fixedDate })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Cloud Conflict Copy Entry")
        try await vm.save()
        try await vm.saveAsConflictCopy()
        let calls = await recorder.allCalls()
        XCTAssertEqual(calls.count, 2)
        let first = "/Vaults/\(expectedConflictFilename(originalFilename: "vault.kdbx", date: fixedDate))"
        XCTAssertEqual(calls[0].filename, first)
        XCTAssertEqual(calls[1].filename, (first as NSString).deletingPathExtension + " 2.kdbx")
        XCTAssertTrue(calls.allSatisfy { $0.bytes == bytes })
        XCTAssertNotNil(calls[0].batchID)
        XCTAssertEqual(calls[0].batchID, calls[1].batchID)
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
    }

    func testSaveAsConflictCopyRetriesNumberedNameAfterWebDAVProvesTheNameTaken() async throws {
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        let root = AppGroupContainer.url.appendingPathComponent("conflict-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var creationEnvironment = CloudFileCreationCoordinator.Environment.live
        creationEnvironment.queue.appGroupContainerURL = { root }
        creationEnvironment.queue.createDirectory = { try createDurableDirectory(at: $0, anchor: root) }
        creationEnvironment.queue.postDarwinNotification = {}
        let fixedDate = Date(timeIntervalSince1970: 1_775_603_700)
        let taken = "/Vaults/\(expectedConflictFilename(originalFilename: "vault.kdbx", date: fixedDate))"
        let numbered = (taken as NSString).deletingPathExtension + " 2.kdbx"
        let requests = OSAllocatedUnfairLock<[(String, String)]>(initialState: [])
        let provider = WebDAVCloudProvider(client: WebDAVClient(transport: { request in
            let path = request.url.map { WebDAVCloudProvider.serverRelativePath(from: $0.path) } ?? ""
            let method = request.httpMethod ?? ""
            requests.withLock { $0.append((method, path)) }
            let status: Int
            var body = Data()
            if method == "PROPFIND", path == "/dav" + taken {
                status = 207
                body = Data("""
                <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>\(request.url?.path ?? "")</d:href>\
                <d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """.utf8)
            } else if method == "PROPFIND" { status = 404 } else { status = 201 }
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"new\""])!)
        }), credentialLoader: { _ in WebDAVCredential(serverURL: "https://host.example.com/dav/", username: "u", password: "p") })
        let bytes = Data("encrypted conflict copy".utf8)
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let fixtureData = try Data(contentsOf: fixtureURL())
        let creation = creationEnvironment
        let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: DatabaseListStore.cacheLocation(for: reference), data: fixtureData, status: .current)
        }, cloudSaveOperation: { _, _, _, _, _, _, _, _ in
            .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
        }, conflictCopyEncryptionOperation: { _, _, _ in bytes }, cloudConflictCopyOperation: { reference, fileID, payload, batchID in
            try await DatabaseViewModel.writeConflictCopyToCloud(reference: reference, fileID: fileID, bytes: payload, batchID: batchID,
                providerResolver: { _ in provider }, creationEnvironment: creation)
        }, conflictCopyDateProvider: { fixedDate })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "WebDAV Conflict Copy Entry")
        try await vm.save()
        try await vm.saveAsConflictCopy()

        let sent = requests.withLock { $0 }
        XCTAssertEqual(sent.filter { $0.0 == "PUT" }.map(\.1), ["/dav" + numbered], "The taken name must never receive a PUT")
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
        let records = try PendingUploadQueue.listCreations(environment: creationEnvironment.queue)
        XCTAssertEqual(records.map(\.intent.phase), [.completed], "The proven sibling is cleaned once the numbered copy completes")
        XCTAssertEqual(records.first?.intent.target, numbered)
    }

    func testConflictCopyDoesNotRetryAfterAuthorityChanges() async throws {
        let recorder = ConflictCopyRecorder()
        let gate = AsyncGate()
        let started = expectation(description: "first creation started")
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let fixtureData = try Data(contentsOf: fixtureURL())
        let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: DatabaseListStore.cacheLocation(for: reference), data: fixtureData, status: .current)
        }, cloudSaveOperation: { _, _, _, _, _, _, _, _ in
            .conflict(remoteSHA512: Data([1]), remoteData: Data([2]))
        }, conflictCopyEncryptionOperation: { _, _, _ in Data([3]) }, cloudConflictCopyOperation: { _, path, bytes, _ in
            await recorder.record(filename: path, bytes: bytes)
            await gate.pause(started: started)
            throw CloudProviderError.conflict(remoteRev: nil)
        })
        defer { vm.lock(); Task { await gate.resume() } }
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Conflict")
        try await vm.save()
        let work = Task { try await vm.saveAsConflictCopy() }
        await fulfillment(of: [started], timeout: 5)
        await gate.waitUntilPaused()
        var changed = vm.databaseReference
        changed.keyFileBookmarkData = Data([9])
        DatabaseListStore.testUpsert(changed)
        await gate.resume()
        do { try await work.value; XCTFail("Expected authority rejection") } catch {}
        let calls = await recorder.allCalls()
        XCTAssertEqual(calls.count, 1)
        XCTAssertNotNil(vm.draft)
        XCTAssertNotNil(vm.saveConflict)
    }

    func testConflictCopyRejectsChangedTargetOrFactorsDuringEncryption() async throws {
        for changeTarget in [true, false] {
            let reference = makeCloudReference(remoteRev: "rev-A")
            DatabaseListStore.testUpsert(reference)
            let fixtureData = try Data(contentsOf: fixtureURL())
            let gate = AsyncGate()
            let started = expectation(description: "encryption started")
            let recorder = ConflictCopyRecorder()
            let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
                CloudSyncResolution(reference: reference, localURL: DatabaseListStore.cacheLocation(for: reference), data: fixtureData, status: .current)
            }, cloudSaveOperation: { _, _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: Data([1]), remoteData: Data([2]))
            }, conflictCopyEncryptionOperation: { _, _, _ in
                await gate.pause(started: started)
                return Data([3])
            }, cloudConflictCopyOperation: { _, path, bytes, _ in
                await recorder.record(filename: path, bytes: bytes)
            })
            defer { vm.lock(); Task { await gate.resume() } }
            await vm.unlock(password: fixturePassword)
            vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Conflict")
            try await vm.save()
            let work = Task { try await vm.saveAsConflictCopy() }
            await fulfillment(of: [started], timeout: 1)
            await gate.waitUntilPaused()
            var changed = vm.databaseReference
            if changeTarget {
                changed.source = .cloud(CloudSyncMetadata(provider: "dropbox", accountId: "other", fileId: "/other", displayPath: "/other", remoteContentHash: nil, remoteModifiedAt: nil, lastSyncedAt: nil, lastSyncIssue: nil))
            } else { changed.keyFileBookmarkData = Data([9]) }
            DatabaseListStore.testUpsert(changed)
            await gate.resume()
            do { try await work.value; XCTFail("Expected authority rejection") } catch {}
            let call = await recorder.firstCall()
            XCTAssertNil(call)
        }
    }

    // MARK: - Conflict copies are create-only (M8)

    func testConflictCopyToCloudUsesCreateOnlyUploadNeverOverwrite() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        let provider = ConflictCopyCloudProvider()
        let originalRows = DatabaseListStore.databases
        let originalMarkers = PendingUploadQueue.listMarkers(for: reference.id)
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        let root = AppGroupContainer.url.appendingPathComponent("conflict-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var creationEnvironment = CloudFileCreationCoordinator.Environment.live
        creationEnvironment.queue.appGroupContainerURL = { root }
        creationEnvironment.queue.createDirectory = { try createDurableDirectory(at: $0, anchor: root) }
        creationEnvironment.queue.postDarwinNotification = {}

        try await DatabaseViewModel.writeConflictCopyToCloud(
            reference: reference,
            fileID: "/Vaults/vault (conflict 2026-04-07 161500).kdbx",
            bytes: Data("conflict-copy".utf8),
            providerResolver: { _ in provider }, creationEnvironment: creationEnvironment
        )

        XCTAssertEqual(provider.createdPaths, ["/Vaults/vault (conflict 2026-04-07 161500).kdbx"])
        let record = try XCTUnwrap(PendingUploadQueue.listCreations(environment: creationEnvironment.queue).first)
        XCTAssertEqual(record.intent.phase, .completed)
        XCTAssertTrue(record.intent.isConflictCopy)
        XCTAssertNotEqual(record.intent.referenceTemplate.id, reference.id)
        XCTAssertFalse(DatabaseListStore.databases.contains(where: { $0.id == record.intent.referenceTemplate.id }))
        XCTAssertEqual(DatabaseListStore.databases, originalRows)
        XCTAssertEqual(PendingUploadQueue.listMarkers(for: reference.id).map(\.id), originalMarkers.map(\.id))
        XCTAssertEqual(
            provider.uploadCallCount,
            0,
            "`upload` overwrites on every provider, which is what destroyed earlier conflict copies."
        )
    }

    func testConflictCopyToCloudDoesNotRetryAnAmbiguousConflict() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        let provider = ConflictCopyCloudProvider()
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        let root = AppGroupContainer.url.appendingPathComponent("conflict-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var creationEnvironment = CloudFileCreationCoordinator.Environment.live
        creationEnvironment.queue.appGroupContainerURL = { root }
        creationEnvironment.queue.createDirectory = { try createDurableDirectory(at: $0, anchor: root) }
        creationEnvironment.queue.postDarwinNotification = {}
        // Two resolutions inside the same second: the first copy already
        // occupies the name, so create-only rejects it.
        provider.pathsRejectedAsExisting = [
            "/Vaults/vault (conflict 2026-04-07 161500).kdbx",
            "/Vaults/vault (conflict 2026-04-07 161500) 2.kdbx",
        ]

        do {
            try await DatabaseViewModel.writeConflictCopyToCloud(reference: reference,
                fileID: "/Vaults/vault (conflict 2026-04-07 161500).kdbx", bytes: Data("conflict-copy".utf8),
                providerResolver: { _ in provider }, creationEnvironment: creationEnvironment)
            XCTFail("Expected conflict")
        } catch let error as CloudFileCreationCoordinator.UncertainCreation {
            guard case .conflict = error.underlying as? CloudProviderError else { return XCTFail("Expected conflict") }
        }
        XCTAssertEqual(provider.createdPaths, ["/Vaults/vault (conflict 2026-04-07 161500).kdbx"])
        let intents = try PendingUploadQueue.listCreations(environment: creationEnvironment.queue)
        XCTAssertEqual(intents.first?.intent.phase, .attempting)
        XCTAssertEqual(try CloudFileCreationCoordinator.export(operationID: XCTUnwrap(intents.first?.intent.operationID), environment: creationEnvironment), Data("conflict-copy".utf8))
        XCTAssertEqual(provider.uploadCallCount, 0)
    }

    func testConflictCopyToCloudSurfacesNonConflictFailuresImmediately() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        let provider = ConflictCopyCloudProvider()
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        let root = AppGroupContainer.url.appendingPathComponent("conflict-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var creationEnvironment = CloudFileCreationCoordinator.Environment.live
        creationEnvironment.queue.appGroupContainerURL = { root }
        creationEnvironment.queue.createDirectory = { try createDurableDirectory(at: $0, anchor: root) }
        creationEnvironment.queue.postDarwinNotification = {}
        provider.createFailure = .insufficientSpace

        do {
            try await DatabaseViewModel.writeConflictCopyToCloud(
                reference: reference,
                fileID: "/Vaults/vault (conflict 2026-04-07 161500).kdbx",
                bytes: Data("conflict-copy".utf8),
                providerResolver: { _ in provider }, creationEnvironment: creationEnvironment
            )
            XCTFail("Expected the provider error to surface.")
        } catch let error as CloudFileCreationCoordinator.UncertainCreation {
            XCTAssertEqual(error.underlying as? CloudProviderError, .insufficientSpace)
        }

        XCTAssertEqual(provider.createdPaths.count, 1, "A real failure must not be retried under new names.")
    }

    func testConflictCopyFilenameCarriesSecondsSoNearbyResolutionsDiffer() throws {
        let vm = try makeViewModel(conflictCopyDateProvider: { Date(timeIntervalSince1970: 1_775_603_700) })
        let other = try makeViewModel(conflictCopyDateProvider: { Date(timeIntervalSince1970: 1_775_603_730) })

        let first = vm.conflictCopyFilename(for: "test.kdbx")
        let second = other.conflictCopyFilename(for: "test.kdbx")

        XCTAssertNotEqual(
            first,
            second,
            "Thirty seconds apart collapsed to one name under minute granularity."
        )
        XCTAssertTrue(first.hasSuffix(".kdbx"))
    }

    // MARK: - Save serialization and lock safety (M9, L2)

    func testConsecutiveOrdinarySavesBothWriteTheFile() async throws {
        let vm = try makeViewModel()
        defer { PendingLocalSaveStore.clearAll() }
        await vm.unlock(password: fixturePassword)

        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "First Save")
        try await vm.save()
        XCTAssertNil(vm.draft)
        // The first save replaced the file (a new inode), so its bookmark is stale; a list refresh renews it.
        _ = DatabaseListStore.resolveDatabaseURL(for: vm.databaseReference, renewBookmark: true)
        vm.reconcileReference(try XCTUnwrap(DatabaseListStore.databases.first { $0.id == vm.databaseReference.id }))
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Second Save")
        do { try await vm.save() } catch { XCTFail("Second save: \(error)") }

        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
        let titles = allEntryTitles(in: try XCTUnwrap(vm.rootGroup))
        XCTAssertTrue(titles.contains("First Save") && titles.contains("Second Save"))
    }

    func testASaveDoesNotFollowAListBookmarkToADifferentFile() async throws {
        let vm = try makeViewModel()
        defer { PendingLocalSaveStore.clearAll() }
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "First Save")
        try await vm.save()

        let original = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: vm.databaseReference, renewBookmark: false))
        let other = original.deletingLastPathComponent().appendingPathComponent("other-\(UUID().uuidString).kdbx")
        try Data(contentsOf: original).write(to: other)
        defer { try? FileManager.default.removeItem(at: other) }
        var relinked = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == vm.databaseReference.id })
        relinked.bookmarkData = try SecurityScopedBookmarkManager.makeBookmarkData(for: other)
        DatabaseListStore.testUpsert(relinked)
        vm.reconcileReference(relinked)
        let otherBytes = try Data(contentsOf: other)

        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Second Save")
        do { try await vm.save(); XCTFail("The save followed a bookmark to another file") } catch {}
        XCTAssertEqual(try Data(contentsOf: other), otherBytes)
        XCTAssertNotNil(vm.draft)
    }

    func testSecondSaveWhileTheFirstIsInFlightIsIgnored() async throws {
        let gate = SaveGate()
        let saveCalls = SaveCallCounter()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, openTimeSHA512, _, _, _ in
                // Only the first save parks on the gate. A reentrant one must
                // never get here at all, and if it does the test has to fail
                // rather than deadlock waiting for a gate nobody will open.
                if await saveCalls.increment() == 1 {
                    await gate.signalStarted()
                    await gate.waitUntilOpen()
                }
                return .saved(newSHA512: openTimeSHA512)
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Reentrant Save Entry")

        let firstSave = Task { try await vm.save() }
        await gate.waitUntilStarted()
        XCTAssertTrue(vm.isSaving)

        // The macOS ⌘S path can reach this while the first save is still out,
        // because `isDirty` stays true for the whole flight.
        try await vm.save()

        let callsDuringFlight = await saveCalls.value
        XCTAssertEqual(callsDuringFlight, 1, "The reentrant save must not start a second upload.")
        XCTAssertNotNil(vm.draft)

        await gate.open()
        try await firstSave.value

        let callsAfterCompletion = await saveCalls.value
        XCTAssertEqual(callsAfterCompletion, 1)
        XCTAssertFalse(vm.isSaving)
        XCTAssertNil(vm.draft)
    }

    func testSaveCompletingAfterLockDoesNotResurrectUnlockedState() async throws {
        let gate = SaveGate()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, openTimeSHA512, _, _, _ in
                await gate.signalStarted()
                await gate.waitUntilOpen()
                return .saved(newSHA512: openTimeSHA512)
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Save After Lock Entry")

        let save = Task { try await vm.save() }
        await gate.waitUntilStarted()

        vm.lock()
        await gate.open()
        try await save.value

        XCTAssertNil(vm.rootGroup, "A completed save must not repopulate a locked session.")
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
        guard case .locked = vm.state else {
            XCTFail("Expected the session to stay locked.")
            return
        }
    }

    func testConflictingSaveCompletingAfterLockDoesNotRaiseAConflictPrompt() async throws {
        let gate = SaveGate()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                await gate.signalStarted()
                await gate.waitUntilOpen()
                return .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Conflict After Lock Entry")

        let save = Task { try await vm.save() }
        await gate.waitUntilStarted()

        vm.lock()
        await gate.open()
        try await save.value

        XCTAssertNil(vm.saveConflict, "A conflict sheet must not appear behind the lock screen.")
    }

    func testReloadDiscardingDraftReplacesRootWithFreshTreeFromDiskClearsDraft() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
            },
            reloadOperation: { reference, _ in
                var updatedReference = reference
                updatedReference.nickname = "Reloaded"
                return DatabaseViewModel.ReloadedDatabase(
                    reference: updatedReference,
                    rootGroup: KPGroup(name: "Reloaded Root", entries: [KPEntry(title: "Reloaded Entry")]),
                    meta: KPMeta(),
                    formatVersion: .kdbx4(minor: 0),
                    sessionKey: SymmetricKey(size: .bits256),
                    openTimeSHA512: Data("reloaded-hash".utf8),
                    binaryPool: BinaryPool(rawFields: [])
                )
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved")
        try await vm.save()
        vm.searchText = "discord"
        vm.workspace.navigationPath.append(.entry(UUID()))

        try await vm.reloadDiscardingDraft()

        XCTAssertEqual(vm.rootGroup?.name, "Reloaded Root")
        XCTAssertEqual(vm.rootGroup?.allEntries.map(\.title), ["Reloaded Entry"])
        XCTAssertEqual(vm.databaseReference.nickname, "Reloaded")
        XCTAssertEqual(vm.openTimeSHA512, Data("reloaded-hash".utf8))
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.saveConflict)
        XCTAssertTrue(vm.workspace.navigationPath.isEmpty)
        XCTAssertEqual(vm.searchText, "")
        XCTAssertState(vm.state, is: .unlocked)
    }

    func testLockWhileDirtyRequiresExplicitConfirmation() async throws {
        let vm = try makeViewModel()

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved Entry")

        vm.lockRequest(manuallyTriggered: true)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNotNil(vm.draft)
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: true, reason: .draft, cause: .manual))
        XCTAssertFalse(vm.pendingLockRequest?.requiresAuthenticationToContinueEditing == true)

        vm.lockRequest(force: true)

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.draft)
        XCTAssertNil(vm.pendingLockRequest)
    }

    func testManualKeepEditingPreservesDirtyDraftWithoutAuthentication() async throws {
        let vm = try makeViewModel()

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved Entry")
        vm.lockRequest(manuallyTriggered: true)

        await vm.continueEditingAfterLockRequest()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNotNil(vm.draft)
        XCTAssertNil(vm.pendingLockRequest)
    }

    func testBackgroundTimeoutWhileDirtyRequiresAuthenticatedResume() async throws {
        let savedAutoLockTimeout = SettingsService.autoLockTimeout
        let savedLockOnBackground = SettingsService.lockOnBackground
        SettingsService.autoLockTimeout = .thirtySeconds
        SettingsService.lockOnBackground = false
        defer {
            SettingsService.autoLockTimeout = savedAutoLockTimeout
            SettingsService.lockOnBackground = savedLockOnBackground
        }

        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try makeViewModel(nowProvider: { clock.now })

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved Background Entry")

        vm.handleSceneDidEnterBackground()
        clock.advance(by: 31)
        vm.handleSceneDidBecomeActive()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNotNil(vm.draft)
        #if os(iOS)
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: false, reason: .draft, cause: .inactivity(.thirtySeconds)))
        #else
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: false, reason: .draft, cause: .background))
        #endif
        XCTAssertTrue(vm.pendingLockRequest?.requiresAuthenticationToContinueEditing == true)
    }

    // MARK: - Lock With An Open Editor

    /// The draft stays clean while the user types, so a lock trigger used to
    /// fire immediately and take the editor down with the typing still in it.
    func testLockWhileEditorHasUnsavedChangesDefersDespiteCleanDraft() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        XCTAssertFalse(vm.isDirty)

        vm.setEditorHasUnsavedChanges(true, editorID: UUID())
        vm.lockRequest()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: false, reason: .openEditor, cause: .system))
    }

    func testForcedLockStillLocksWithAnUnsavedEditor() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.setEditorHasUnsavedChanges(true, editorID: UUID())

        vm.lockRequest(force: true)

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.pendingLockRequest)
        XCTAssertFalse(vm.hasUnsavedEditor)
    }

    func testResumingAnEditorLockRequestLocksOnceNothingIsUnsaved() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let editorID = UUID()
        vm.setEditorHasUnsavedChanges(true, editorID: editorID)
        vm.lockRequest()
        let request = try XCTUnwrap(vm.pendingLockRequest)

        vm.setEditorHasUnsavedChanges(false, editorID: editorID)
        vm.resumeLockRequest(request)

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.pendingLockRequest)
    }

    /// A write that fails on the way out must not let the lock complete
    /// silently; it hands off to the prompt that owns a dirty draft.
    func testResumingAnEditorLockRequestFallsBackToTheDraftPromptWhenTheWriteFailed() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let editorID = UUID()
        vm.setEditorHasUnsavedChanges(true, editorID: editorID)
        vm.lockRequest()
        let request = try XCTUnwrap(vm.pendingLockRequest)

        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Written To Draft")
        vm.setEditorHasUnsavedChanges(false, editorID: editorID)
        vm.resumeLockRequest(request)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: false, reason: .draft, cause: .system))
    }

    func testSaveAndLockAfterLockRequestLocksWhenTheRetrySucceeds() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .saved(newSHA512: Data("retried-save".utf8))
            }
        )
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Retry Me")
        vm.lockRequest()
        XCTAssertEqual(vm.pendingLockRequest?.reason, .draft)

        await vm.saveAndLockAfterLockRequest()

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.pendingLockRequest)
        XCTAssertNil(vm.draft)
    }

    /// The request is cleared before the retry writes, but the lock it asked
    /// for still counts as pending until the save returns.
    func testSaveAndLockAfterLockRequestKeepsTheLockPendingWhileItSaves() async throws {
        let probe = LockPendingProbe()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                await probe.record()
                return .saved(newSHA512: Data("retried-save".utf8))
            }
        )
        probe.viewModel = vm
        await vm.unlock(password: fixturePassword)
        XCTAssertFalse(vm.isLockPending)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Retry Me")
        vm.lockRequest()
        XCTAssertTrue(vm.isLockPending)

        await vm.saveAndLockAfterLockRequest()

        XCTAssertEqual(probe.observations, [true])
        XCTAssertState(vm.state, is: .locked)
        XCTAssertFalse(vm.isLockPending)
    }

    func testSaveAndLockAfterLockRequestKeepsThePromptWhenTheRetryFails() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                throw SaveError.saveContextUnavailable
            }
        )
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unwritable")
        vm.lockRequest()

        await vm.saveAndLockAfterLockRequest()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: false, reason: .draft, cause: .system))
        XCTAssertNotNil(vm.draft)
    }

    /// Keep Editing after an automatic lock has to prove the user is back.
    func testKeepEditingAfterAutomaticLockCompletesTheLockWhenOwnerAuthIsUnavailable() async throws {
        let vm = try makeViewModel(deviceOwnerAuthAvailabilityCheck: { false })
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Automatic Lock Entry")
        vm.lockRequest()

        await vm.continueEditingAfterLockRequest()

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.pendingLockRequest)
        XCTAssertNil(vm.draft)
    }

    func testSaveAndLockCompletionCannotLockTheNextCycle() async throws {
        let gate = SaveGate()
        let vm = try makeViewModel(localSaveOperation: { _, _, _, _, _, _, _ in
            await gate.signalStarted()
            await gate.waitUntilOpen()
            return .saved(newSHA512: Data([1]))
        })
        await vm.unlock(password: fixturePassword)
        try vm.createGroup(named: "Old Draft", in: try XCTUnwrap(vm.visibleRootGroupID))
        vm.lockRequest(manuallyTriggered: true)
        let save = Task { await vm.saveAndLockAfterLockRequest() }
        await gate.waitUntilStarted()
        vm.lockRequest(force: true)
        await vm.unlock(password: fixturePassword)
        await gate.open()
        await save.value
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNil(vm.pendingLockRequest)
        vm.lockRequest(force: true)
    }

    func testKeepEditingAuthenticationCannotLockOrDismissARequestInTheNextCycle() async throws {
        let gate = SaveGate()
        let url = try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self))
        let vm = DatabaseViewModel(databaseReference: try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: false),
            quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false },
            deviceOwnerAuthAvailabilityCheck: { true }, secretAccess: SecretAccessGate(prompt: { _ in
                await gate.signalStarted()
                await gate.waitUntilOpen()
            }))
        await vm.unlock(password: fixturePassword)
        try vm.createGroup(named: "Old Draft", in: try XCTUnwrap(vm.visibleRootGroupID))
        vm.lockRequest()
        let resume = Task { await vm.continueEditingAfterLockRequest() }
        await gate.waitUntilStarted()
        vm.lockRequest(force: true)
        await vm.unlock(password: fixturePassword)
        try vm.createGroup(named: "New Draft", in: try XCTUnwrap(vm.visibleRootGroupID))
        vm.lockRequest()
        let request = vm.pendingLockRequest
        await gate.open()
        await resume.value
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertEqual(vm.pendingLockRequest, request)
        XCTAssertTrue(vm.isDirty)
        vm.lockRequest(force: true)
    }

    func testKeepEditingAfterManualLockNeedsNoOwnerAuthentication() async throws {
        let vm = try makeViewModel(deviceOwnerAuthAvailabilityCheck: { false })
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Manual Lock Entry")
        vm.lockRequest(manuallyTriggered: true)

        await vm.continueEditingAfterLockRequest()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNil(vm.pendingLockRequest)
        XCTAssertNotNil(vm.draft)
    }

    #if os(macOS)

    // MARK: - Window Close (macOS)

    func testCommittedWindowCloseEndsOpeningAndLocksOnlyItsSession() async throws {
        let held = HeldQuickUnlockKeys()
        let keys = QuickUnlockKeys(storedKey: try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil))
        let opening = try makeViewModel(biometricCompositeKeyOperation: { _, _ in try await held.keys() })
        let other = try makeViewModel()
        await other.unlock(password: fixturePassword)
        defer { opening.lock(); other.lock() }
        let store = DatabaseSessionStore()
        store.adopt(opening)
        store.adopt(other)
        store.activeSessionID = other.databaseReference.id
        let registry = MacDatabaseWindowRegistry(sessionStore: store)
        let window = NSWindow()
        let otherWindow = NSWindow()
        registry.register(window, databaseID: opening.databaseReference.id)
        registry.register(otherWindow, databaseID: other.databaseReference.id)
        let guardUnderTest = MacWindowCloseGuard(registry: registry)
        let attempt = Task { await opening.unlockWithBiometrics() }
        var waiting = false
        for _ in 0..<100 {
            waiting = await held.isWaiting
            if waiting { break }
            await Task.yield()
        }
        XCTAssertTrue(waiting)
        XCTAssertEqual(opening.state, .unlocking)

        XCTAssertTrue(guardUnderTest.windowShouldClose(window))
        guardUnderTest.windowWillClose(window)
        XCTAssertEqual(opening.state, .locked)

        // The prompt answering after the close must not open the database.
        await held.finish(with: keys)
        let result = await attempt.value
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(opening.state, .locked)
        XCTAssertNil(opening.sessionKey)
        XCTAssertNil(opening.rootGroup)
        XCTAssertNil(registry.registration(for: window))
        XCTAssertTrue(store.session(for: opening.databaseReference.id) === opening)
        XCTAssertEqual(other.state, .unlocked)
        XCTAssertNotNil(other.sessionKey)
        XCTAssertTrue(registry.session(for: otherWindow) === other)
    }

    func testFailedWindowCloseSaveKeepsRegistrationSessionAndSecrets() async throws {
        let saveAttempted = expectation(description: "Close attempted the save")
        let vm = try makeViewModel(localSaveOperation: { _, _, _, _, _, _, _ in
            saveAttempted.fulfill()
            throw SaveError.saveContextUnavailable
        })
        await vm.unlock(password: fixturePassword)
        defer { vm.lock() }
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved")
        let store = DatabaseSessionStore()
        store.adopt(vm)
        let registry = MacDatabaseWindowRegistry(sessionStore: store)
        let window = NSWindow()
        registry.register(window, databaseID: vm.databaseReference.id)
        var closed = false
        let guardUnderTest = MacWindowCloseGuard(registry: registry,
            prompt: { _, _ in .save }, closeWindow: { _ in closed = true })
        XCTAssertFalse(guardUnderTest.windowShouldClose(window))
        await fulfillment(of: [saveAttempted], timeout: 10)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while vm.pendingLockRequest == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(vm.pendingLockRequest)
        XCTAssertTrue(vm.isDirty)
        XCTAssertFalse(closed)
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNotNil(vm.sessionKey)
        XCTAssertTrue(registry.session(for: window) === vm)
        XCTAssertTrue(store.session(for: vm.databaseReference.id) === vm)
        registry.unregister(window)
    }

    func testCancelledCloseDoesNotLockAfterAnInFlightSaveFinishes() async throws {
        actor HeldSave {
            var continuation: CheckedContinuation<SaveResult, Never>?
            var waiting: Bool { continuation != nil }
            func save() async -> SaveResult {
                await withCheckedContinuation { continuation = $0 }
            }
            func finish() {
                continuation?.resume(returning: .saved(newSHA512: Data("saved".utf8)))
                continuation = nil
            }
        }
        let held = HeldSave()
        let vm = try makeViewModel(localSaveOperation: { _, _, _, _, _, _, _ in await held.save() })
        await vm.unlock(password: fixturePassword)
        defer { vm.lock() }
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Saving")
        XCTAssertEqual(vm.requestWindowClose(), .promptForUnsavedDraft)
        let save = Task { await vm.saveAndCloseWindow() }
        var waiting = false
        for _ in 0..<100 {
            waiting = await held.waiting
            if waiting { break }
            await Task.yield()
        }
        XCTAssertTrue(waiting)
        vm.cancelWindowClose()
        await held.finish()
        await save.value
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNotNil(vm.sessionKey)
        XCTAssertFalse(vm.isLockPending)
    }

    /// A clean session's close waits out its encryption-settings write, so
    /// the session is never retired under that write; then it closes.
    func testWindowCloseWaitsForASettingsWriteThenCloses() async throws {
        let held = HeldSettingsWrite()
        let (vm, window, guardUnderTest, closes) = try await makeSettingsWriteClose(held)
        defer { vm.lock() }
        let write = Task { try await vm.changeEncryptionSettings(cipher: .chacha20, keyDerivation: nil, isCompressed: nil) }
        await held.waitUntilWriting()
        vm.lockRequest(force: true)

        XCTAssertEqual(vm.requestWindowClose(), .waitForSave, "Locked or not, the write holds the close")
        XCTAssertFalse(guardUnderTest.windowShouldClose(window))
        XCTAssertFalse(guardUnderTest.windowShouldClose(window), "A repeated close does not stack")
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(closes.value, 0)

        await held.finish(.success(.saved(newSHA512: Data("saved".utf8))))
        try await write.value
        for _ in 0..<100 where closes.value == 0 { await Task.yield() }
        XCTAssertEqual(closes.value, 1)
    }

    /// A failed key or settings change reports only in its window, so the window stays.
    func testWindowCloseKeepsTheWindowWhenItsSettingsWriteFails() async throws {
        let held = HeldSettingsWrite()
        let (vm, window, guardUnderTest, closes) = try await makeSettingsWriteClose(held)
        defer { vm.lock() }
        let write = Task { try await vm.changeEncryptionSettings(cipher: .chacha20, keyDerivation: nil, isCompressed: nil) }
        await held.waitUntilWriting()

        XCTAssertFalse(guardUnderTest.windowShouldClose(window))
        await held.finish(.failure(SaveError.saveContextUnavailable))
        do {
            try await write.value
            XCTFail("The write was held to fail")
        } catch {}
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(closes.value, 0)
        XCTAssertEqual(vm.failedSettingsWriteCount, 1)
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNil(vm.onWindowCloseGranted)
        XCTAssertTrue(guardUnderTest.windowShouldClose(window), "Closing again is the user's own choice")
    }

    private actor HeldSettingsWrite {
        private var continuation: CheckedContinuation<SaveResult, Error>?
        func write() async throws -> SaveResult {
            try await withCheckedThrowingContinuation { continuation = $0 }
        }
        func waitUntilWriting() async {
            while continuation == nil { await Task.yield() }
        }
        func finish(_ result: Result<SaveResult, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    @MainActor
    private final class CloseCounter {
        var value = 0
    }

    private func makeSettingsWriteClose(_ held: HeldSettingsWrite) async throws
        -> (DatabaseViewModel, NSWindow, MacWindowCloseGuard, CloseCounter) {
        let vm = try makeViewModel(localSaveOperation: { _, _, _, _, _, _, _ in try await held.write() })
        await vm.unlock(password: fixturePassword)
        let store = DatabaseSessionStore()
        store.adopt(vm)
        let registry = MacDatabaseWindowRegistry(sessionStore: store)
        let window = NSWindow()
        registry.register(window, databaseID: vm.databaseReference.id)
        let closes = CloseCounter()
        let guardUnderTest = MacWindowCloseGuard(registry: registry, prompt: { _, _ in .cancel },
            closeWindow: { _ in closes.value += 1 })
        return (vm, window, guardUnderTest, closes)
    }

    func testWindowCloseIsAllowedWhileLocked() throws {
        let vm = try makeViewModel()

        XCTAssertEqual(vm.requestWindowClose(), .close)
    }

    func testWindowCloseIsAllowedWhenNothingIsUnsaved() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.requestWindowClose(), .close)
        XCTAssertNil(vm.pendingLockRequest)
    }

    /// ⌘W with an editor holding fields: the editor prompts, because only it
    /// can save them. Manually triggered, so Keep Editing needs no owner
    /// authentication — the user is right there, cancelling their own close.
    func testWindowCloseWithAnUnsavedEditorDefersToItsPrompt() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.setEditorHasUnsavedChanges(true, editorID: UUID())

        XCTAssertEqual(vm.requestWindowClose(), .waitForEditorPrompt)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: true, reason: .openEditor, cause: .manual))
    }

    func testWindowCloseIsGrantedOnceTheEditorPromptEndsInALock() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let editorID = UUID()
        vm.setEditorHasUnsavedChanges(true, editorID: editorID)
        var grantCount = 0
        vm.onWindowCloseGranted = { grantCount += 1 }

        XCTAssertEqual(vm.requestWindowClose(), .waitForEditorPrompt)
        let request = try XCTUnwrap(vm.pendingLockRequest)
        vm.setEditorHasUnsavedChanges(false, editorID: editorID)
        vm.resumeLockRequest(request)

        XCTAssertState(vm.state, is: .locked)
        XCTAssertEqual(grantCount, 1)
    }

    /// Keep Editing is the Cancel of the close it was holding: the window
    /// stays open and the session is untouched.
    func testKeepEditingCancelsTheWaitingWindowClose() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.setEditorHasUnsavedChanges(true, editorID: UUID())
        var grantCount = 0
        vm.onWindowCloseGranted = { grantCount += 1 }
        XCTAssertEqual(vm.requestWindowClose(), .waitForEditorPrompt)

        await vm.continueEditingAfterLockRequest()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNil(vm.pendingLockRequest)
        XCTAssertEqual(grantCount, 0)

        // The close is no longer waiting, so a later lock must not close a
        // window the user chose to keep.
        vm.lockRequest(force: true)
        XCTAssertEqual(grantCount, 0)
    }

    func testWindowCloseWithADirtyDraftAsksTheCaller() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved Entry")

        XCTAssertEqual(vm.requestWindowClose(), .promptForUnsavedDraft)

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNil(vm.pendingLockRequest, "the caller owns this prompt, not the workspace")
    }

    func testSaveAndCloseWindowGrantsTheCloseWhenTheRetrySucceeds() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .saved(newSHA512: Data("closed-after-save".utf8))
            }
        )
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Retry Then Close")
        var grantCount = 0
        vm.onWindowCloseGranted = { grantCount += 1 }
        XCTAssertEqual(vm.requestWindowClose(), .promptForUnsavedDraft)

        await vm.saveAndCloseWindow()

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.draft)
        XCTAssertEqual(grantCount, 1)
    }

    /// A retry can fail again: the window stays open on the workspace prompt,
    /// with the close still waiting for an answer.
    func testSaveAndCloseWindowKeepsTheWindowWhenTheRetryFails() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                throw SaveError.saveContextUnavailable
            }
        )
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unwritable")
        var grantCount = 0
        vm.onWindowCloseGranted = { grantCount += 1 }
        XCTAssertEqual(vm.requestWindowClose(), .promptForUnsavedDraft)

        await vm.saveAndCloseWindow()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNotNil(vm.draft)
        XCTAssertEqual(vm.pendingLockRequest, .init(manuallyTriggered: true, reason: .draft, cause: .manual))
        XCTAssertEqual(grantCount, 0)

        // Answering that prompt with Lock and Discard finishes the close.
        vm.lockRequest(force: true, manuallyTriggered: true)
        XCTAssertEqual(grantCount, 1)
    }

    func testDiscardAndCloseWindowLocksAndGrantsTheClose() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Discarded On Close")
        var grantCount = 0
        vm.onWindowCloseGranted = { grantCount += 1 }
        XCTAssertEqual(vm.requestWindowClose(), .promptForUnsavedDraft)

        vm.discardAndCloseWindow()

        XCTAssertState(vm.state, is: .locked)
        XCTAssertNil(vm.draft)
        XCTAssertEqual(grantCount, 1)
    }

    func testCancelWindowCloseLeavesTheSessionExactlyAsItWas() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Kept Open")
        var grantCount = 0
        vm.onWindowCloseGranted = { grantCount += 1 }
        XCTAssertEqual(vm.requestWindowClose(), .promptForUnsavedDraft)

        vm.cancelWindowClose()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNotNil(vm.draft)
        XCTAssertNil(vm.pendingLockRequest)
        XCTAssertEqual(grantCount, 0)

        // A cancelled close must not be granted by some later lock.
        vm.lockRequest(force: true)
        XCTAssertEqual(grantCount, 0)
    }

    /// The prompt's own actions are no-ops without a close waiting on them, so
    /// a stray call can never lock a session on its own.
    func testCloseActionsDoNothingWithoutAPendingClose() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Untouched")

        vm.discardAndCloseWindow()
        await vm.saveAndCloseWindow()

        XCTAssertState(vm.state, is: .unlocked)
        XCTAssertNotNil(vm.draft)
    }

    #endif

    func testSetReadOnlyUpdatesInMemoryReferenceAndStore() throws {
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = DatabaseViewModel(databaseReference: reference)
        XCTAssertFalse(vm.isReadOnly)

        vm.setReadOnly(true)

        XCTAssertTrue(vm.isReadOnly)
        let stored = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        XCTAssertTrue(stored.isReadOnly)

        vm.setReadOnly(false)

        XCTAssertFalse(vm.isReadOnly)
        let storedAfterOff = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        XCTAssertFalse(storedAfterOff.isReadOnly)
    }

    func testRealRekeyWithPersistentParentDenialSettlesNewEpochAndKeepsLaterDraftForExplicitSave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("rekey.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let gate = InFlightSaveGate()
        let counts = OSAllocatedUnfairLock(initialState: (crypto: 0, replacement: 0, rekey: 0))
        let live = LocalDatabaseSaver.Environment.live
        var environment = live
        environment.encryptDraft = { draft, key, header, policy in
            counts.withLock { $0.crypto += 1 }
            return try live.encryptDraft(draft, key, header, policy)
        }
        environment.replaceFileAtomically = { data, target, baseline, authorization in
            counts.withLock { $0.replacement += 1 }
            var io = LocalDatabaseSaver.ReplacementIO()
            io.synchronize = { _ in throw POSIXError(.EACCES) }
            return try LocalDatabaseSaver.replaceFileAtomically(data, at: target,
                expectedSHA512: baseline, authorization: authorization, io: io)
        }
        let configured = environment
        let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            if newKey != nil { counts.withLock { $0.rekey += 1 }; await gate.parkFirstCall() }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: configured)
        })
        await vm.unlock(password: fixturePassword)
        let rekey = Task { try await vm.changeMasterKey(newPassword: "new durable epoch", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
        do {
            try await gate.firstCallStarted(for: rekey)
            let root = try XCTUnwrap(vm.rootGroup)
            try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: root),
                draft: EntryDraftPayload(title: "Edit During Rekey", password: "kept")))
            await gate.releaseFirstCall()
            do { try await rekey.value; XCTFail("Expected terminal file warning") }
            catch { XCTAssertTrue(error is SaveDurabilityWarning) }
            let installed = try Data(contentsOf: url)
            let newKey = try KDBXCrypto.compositeKey(password: "new durable epoch", keyFileData: nil)
            XCTAssertEqual(vm.compositeKey, newKey)
            XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(installed))
            XCTAssertTrue(vm.isDirty)
            XCTAssertEqual(counts.withLock { $0.crypto }, 1)
            XCTAssertEqual(counts.withLock { $0.replacement }, 1)
            let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
            XCTAssertNil(recovery.admission)
            XCTAssertTrue(try XCTUnwrap(recovery.keyEvidence).targetDurabilityUnconfirmed)
            XCTAssertFalse(recovery.needsRecovery)
            let export = try await vm.makeLocalRecoveryExport()
            let exported = try KDBXParser.parse(data: export.data, compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
            XCTAssertTrue(exported.allEntries.contains { $0.title == "Edit During Rekey" })
            XCTAssertTrue(vm.isDirty, "Export never discards this session's edits")
            do { try await vm.save(); XCTFail("Persistent directory denial still produces a warning") }
            catch { XCTAssertTrue(error is SaveDurabilityWarning) }
            XCTAssertEqual(counts.withLock { $0.rekey }, 1)
            XCTAssertEqual(counts.withLock { $0.crypto }, 2)
            let saved = try KDBXParser.parse(data: Data(contentsOf: url), compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
            XCTAssertTrue(saved.allEntries.contains { $0.title == "Edit During Rekey" })
            XCTAssertFalse(vm.isDirty)
            vm.lock()
            let restarted = try makeViewModel(reference: try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id }))
            await restarted.unlock(password: "new durable epoch")
            XCTAssertEqual(restarted.state, .unlocked)
            XCTAssertEqual(restarted.openTimeSHA512, FileDigest.sha512(try Data(contentsOf: url)))
            restarted.lock()
        } catch {
            await gate.releaseFirstCall()
            _ = await rekey.result
            throw error
        }
    }

    func testRealCommittedRekeyAfterLockUpdatesPersistentKeyWithoutRestoringSessionSecrets() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("locked-rekey.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let gate = InFlightSaveGate()
        let stored = RekeyedKeyCapture()
        let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            await gate.parkFirstCall()
            var environment = LocalDatabaseSaver.Environment.live
            environment.replaceFileAtomically = { data, target, baseline, authorization in
                var io = LocalDatabaseSaver.ReplacementIO()
                io.synchronize = { _ in throw POSIXError(.EIO) }
                return try LocalDatabaseSaver.replaceFileAtomically(data, at: target,
                    expectedSHA512: baseline, authorization: authorization, io: io)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        }, storedKeyPresenceCheck: { _ in true }, storedKeyStoreOperation: { key, _ in stored.record(oldKey: nil, newKey: key) })
        await vm.unlock(password: fixturePassword)
        let task = Task { try await vm.changeMasterKey(newPassword: "locked committed key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
        do {
            try await gate.firstCallStarted(for: task)
            vm.lock()
            await gate.releaseFirstCall()
            do { try await task.value; XCTFail("Expected terminal warning") }
            catch { XCTAssertTrue(error is SaveDurabilityWarning) }
            let newKey = try KDBXCrypto.compositeKey(password: "locked committed key", keyFileData: nil)
            XCTAssertEqual(stored.newKey, newKey)
            XCTAssertNotNil(DatabaseListStore.databases.first { $0.id == reference.id }?.lastMasterKeyChangeAt)
            XCTAssertEqual(vm.state, .locked)
            XCTAssertNil(vm.rootGroup)
            XCTAssertNil(vm.compositeKey)
            XCTAssertNil(vm.sessionKey)
            XCTAssertNil(vm.sessionKeyFileData)
            XCTAssertNil(vm.openTimeSHA512)
            _ = try KDBXParser.parse(data: Data(contentsOf: url), compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
        } catch {
            await gate.releaseFirstCall()
            _ = await task.result
            throw error
        }
    }

    func testAssociationFailureAfterRealRekeyKeepsNewKeyAndDraftUntilExplicitMetadataRecovery() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("association-failure.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let registry = AppGroupContainer.url.appendingPathComponent("database-list.json")
        let registryBytes = try Data(contentsOf: registry)
        defer {
            try? FileManager.default.removeItem(at: registry)
            try? registryBytes.write(to: registry, options: .atomic)
        }
        let cryptos = OSAllocatedUnfairLock(initialState: 0)
        let live = LocalDatabaseSaver.Environment.live
        let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            var environment = live
            environment.encryptDraft = { draft, key, header, policy in
                cryptos.withLock { $0 += 1 }
                return try live.encryptDraft(draft, key, header, policy)
            }
            let result = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
            if newKey != nil {
                try FileManager.default.removeItem(at: registry)
                try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: false)
            }
            return result
        })
        await vm.unlock(password: fixturePassword)
        do {
            try await vm.changeMasterKey(newPassword: "association still pending", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            XCTFail("Expected an association warning")
        } catch { XCTAssertTrue(error is SaveAssociationWarning) }
        let newKey = try KDBXCrypto.compositeKey(password: "association still pending", keyFileData: nil)
        XCTAssertEqual(vm.compositeKey, newKey)
        XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(try Data(contentsOf: url)))
        let pending = try XCTUnwrap(PendingLocalSaveStore.recovery(for: reference.id).admission)
        guard case .masterKeyChange(let association?) = pending.purpose else { return XCTFail("Expected rekey ownership") }
        XCTAssertEqual(vm.databaseReference.lastMasterKeyChangeAt, association.changedAt)
        XCTAssertEqual(vm.databaseReference.keyFileBookmarkData, association.bookmarkData)
        XCTAssertEqual(vm.databaseReference.keyFileFilename, association.filename)
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
        try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
            draft: EntryDraftPayload(title: "Draft Behind Publication", password: "keep")))
        do { try await vm.save(); XCTFail("Barrier must block a resend") }
        catch { XCTAssertTrue(error is LocalSaveBeforeReplacementFailure) }
        XCTAssertEqual(cryptos.withLock { $0 }, 1)
        let export = try await vm.makeLocalRecoveryExport()
        let recovered = try KDBXParser.parse(data: export.data, compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertTrue(recovered.allEntries.contains { $0.title == "Draft Behind Publication" })
        XCTAssertTrue(vm.isDirty)
        try FileManager.default.removeItem(at: registry)
        try registryBytes.write(to: registry, options: .atomic)
        let snapshot = try PendingLocalSaveStore.recovery(for: reference.id)
        let admittedCopy = try await LocalDatabaseSaver.exportKeyEpochCopy(XCTUnwrap(snapshot.admission), for: vm.databaseReference)
        XCTAssertEqual(admittedCopy, try Data(contentsOf: url))
        let copied = try KDBXParser.parse(data: admittedCopy, compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .mainApp)
        XCTAssertFalse(copied.rootGroup.allEntries.contains { $0.title == "Draft Behind Publication" })
        XCTAssertTrue(vm.isDirty)
        XCTAssertEqual(try LocalDatabaseSaver.confirmInstalledKeyChange(for: vm.databaseReference, snapshot: snapshot), .resolved)
        XCTAssertNil(try PendingLocalSaveStore.recovery(for: reference.id).admission)
        try await vm.save()
        XCTAssertEqual(cryptos.withLock { $0 }, 2)
        XCTAssertFalse(vm.isDirty)
        vm.lock()
    }

    func testDurableSettlementWithdrawsWitnessAndAnExplicitOlderRestoreUsesMainSemantics() async throws {
        let setup = try await makeLocalInteropSetup()
        let settled = setup.vm.databaseReference
        XCTAssertNil(try PendingLocalSaveStore.recovery(for: settled.id).keyEvidence)
        let epoch = try PendingLocalSaveStore.captureCacheReadLease(for: settled).epochID
        setup.vm.lock()
        try setup.original.write(to: setup.url, options: .atomic)
        try await DatabaseListViewModel().setKeyFile(url: nil, for: settled)
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == settled.id })
        let reopened = try makeViewModel(reference: current)
        defer { reopened.lock() }
        await reopened.unlock(password: fixturePassword)
        XCTAssertEqual(reopened.state, .unlocked)
        let details = PendingLocalRecoveryViewModel(databaseID: current.id, reference: current)
        await details.refresh()
        XCTAssertFalse(details.targetNeedsRecovery)
        try reopened.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(reopened.rootGroup)),
            draft: EntryDraftPayload(title: "Explicitly Restored Old Vault", password: "user choice")))
        try await reopened.save()
        let saved = try Data(contentsOf: setup.url)
        let parsed = try KDBXParser.parse(data: saved, password: fixturePassword, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertTrue(parsed.allEntries.contains { $0.title == "Explicitly Restored Old Vault" })
        XCTAssertNil(try PendingLocalSaveStore.recovery(for: current.id).keyEvidence)
        XCTAssertEqual(try PendingLocalSaveStore.captureCacheReadLease(for: current).epochID, epoch)
        var stale = current
        stale.lastMasterKeyChangeAt = nil
        XCTAssertThrowsError(try PendingLocalSaveStore.captureCacheReadLease(for: stale))
        XCTAssertThrowsError(try PendingLocalSaveStore.prepareSource(saved, for: current.id,
            masterKeyChangedAt: nil, baseCacheSHA512: FileDigest.sha512(saved)))
        let pending = try PendingLocalSaveStore.recovery(for: current.id)
        XCTAssertTrue(PendingLocalSaveStore.saves(for: current.id).isEmpty)
        XCTAssertEqual(try PendingLocalSaveStore.export(XCTUnwrap(pending.receipts.first), for: current.id), saved)
    }

    private func writeSameKeyExternalChange(_ setup: LocalInteropSetup, title: String) async throws {
        let key = try XCTUnwrap(setup.vm.compositeKey)
        try await Task.detached {
            let session = SymmetricKey(size: .bits256)
            let opened = try KDBXParser.parse(data: Data(contentsOf: setup.url), compositeKey: key, sessionKey: session, kdfPolicy: .mainApp)
            let dirty = try DatabaseDraft(rootGroup: opened.rootGroup, meta: opened.meta, sessionKey: session,
                binaryPoolFields: opened.header.innerHeaderBinaryFields).apply(.createEntry(
                    parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: opened.rootGroup),
                    draft: EntryDraftPayload(title: title, password: "external change")))
            try CoordinatedFileReader.writeData(dirty.write(compositeKey: key, header: opened.header, kdfPolicy: .mainApp),
                to: setup.url, options: .atomicProtected)
        }.value
    }

    func testSettledExternalSameKeyConflictUsesExistingMergeReloadAndSaveWithoutAdoption() async throws {
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let setup = try await makeLocalInteropSetup(trace: trace)
        defer { setup.vm.lock() }
        var stage = "draft-edit"
        do {
            try setup.vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(setup.vm.rootGroup)),
                draft: EntryDraftPayload(title: "Local Before Merge", password: "local")))
            stage = "external-write"
            try await writeSameKeyExternalChange(setup, title: "External Before Merge")
            stage = "save-before-merge"
            try await setup.vm.save()
            XCTAssertEqual(setup.vm.saveConflict?.requiresLocalRecovery, false)
            stage = "merge-and-save"
            try await setup.vm.mergeAndSave()
            XCTAssertTrue(setup.vm.rootGroup?.allEntries.contains { $0.title == "Local Before Merge" } == true)
            XCTAssertTrue(setup.vm.rootGroup?.allEntries.contains { $0.title == "External Before Merge" } == true)
            XCTAssertNil(try PendingLocalSaveStore.recovery(for: setup.vm.databaseReference.id).keyEvidence)
            try setup.vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(setup.vm.rootGroup)),
                draft: EntryDraftPayload(title: "Deliberately Discard This Draft", password: "discard")))
            stage = "external-write"
            try await writeSameKeyExternalChange(setup, title: "External Before Reload")
            stage = "save-before-reload"
            try await setup.vm.save()
            XCTAssertEqual(setup.vm.saveConflict?.requiresLocalRecovery, false)
            stage = "reload"
            try await setup.vm.reloadDiscardingDraft()
            XCTAssertFalse(setup.vm.isDirty)
            XCTAssertFalse(setup.vm.rootGroup?.allEntries.contains { $0.title == "Deliberately Discard This Draft" } == true)
            XCTAssertTrue(setup.vm.rootGroup?.allEntries.contains { $0.title == "External Before Reload" } == true)
            try setup.vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(setup.vm.rootGroup)),
                draft: EntryDraftPayload(title: "Explicit After Reload", password: "save")))
            stage = "save-after-reload"
            try await setup.vm.save()
            let parsed = try KDBXParser.parse(data: Data(contentsOf: setup.url), compositeKey: XCTUnwrap(setup.vm.compositeKey),
                sessionKey: XCTUnwrap(setup.vm.sessionKey), kdfPolicy: .mainApp)
            XCTAssertTrue(parsed.rootGroup.allEntries.contains { $0.title == "Explicit After Reload" })
            XCTAssertTrue(parsed.rootGroup.allEntries.contains { $0.title == "External Before Merge" })
            XCTAssertTrue(parsed.rootGroup.allEntries.contains { $0.title == "Local Before Merge" })
            XCTAssertNil(try PendingLocalSaveStore.recovery(for: setup.vm.databaseReference.id).keyEvidence)
        } catch {
            XCTFail(trace.failure(error, at: stage))
            throw error
        }
    }

    func testActiveUnconfirmedConflictCannotReloadDiscardOrMergeAwayTheDraft() async throws {
        let setup = try await makeLocalInteropSetup(unconfirmed: true)
        defer { setup.vm.lock() }
        try setup.vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(setup.vm.rootGroup)),
            draft: EntryDraftPayload(title: "Keep During Recovery", password: "preserve")))
        let draft = try XCTUnwrap(setup.vm.draft)
        try setup.original.write(to: setup.url, options: .atomic)
        try await setup.vm.save()
        XCTAssertEqual(setup.vm.saveConflict?.requiresLocalRecovery, true)
        do { try await setup.vm.reloadDiscardingDraft(); XCTFail("Active recovery cannot discard edits through Reload") }
        catch { XCTAssertTrue(error is PendingLocalSaveStore.OwnershipError) }
        do { try await setup.vm.mergeAndSave(); XCTFail("Active recovery cannot promise normal merge permission") }
        catch { XCTAssertTrue(error is PendingLocalSaveStore.OwnershipError) }
        XCTAssertEqual(setup.vm.draft?.pendingEdits, draft.pendingEdits)
        XCTAssertEqual(setup.vm.state, .unlocked)
        XCTAssertTrue(setup.vm.pendingUploadMergeFailure?.offersLocalRecovery == true)
        XCTAssertTrue(setup.vm.canExportLocalRecoveryDraft)
        XCTAssertEqual(setup.effects.withLock { $0.crypto }, 1)
        XCTAssertEqual(try Data(contentsOf: setup.url), setup.original)
        let copy = try await setup.vm.makeLocalRecoveryExport()
        let opened = try KDBXParser.parse(data: copy.data, compositeKey: XCTUnwrap(setup.vm.compositeKey),
            sessionKey: XCTUnwrap(setup.vm.sessionKey), kdfPolicy: .mainApp)
        XCTAssertTrue(opened.rootGroup.allEntries.contains { $0.title == "Keep During Recovery" })
        let snapshot = try PendingLocalSaveStore.recovery(for: setup.vm.databaseReference.id)
        let cache = DatabaseListStore.cacheLocation(for: setup.vm.databaseReference)
        let ciphertext = try Data(contentsOf: cache)
        XCTAssertEqual(try PendingLocalSaveStore.discard(snapshot, abandonKeyRecord: true), .resolved)
        XCTAssertTrue(PendingLocalSaveStore.isRevoked(setup.vm.databaseReference.id))
        XCTAssertEqual(try Data(contentsOf: cache), ciphertext)
        XCTAssertEqual(setup.vm.draft?.pendingEdits, draft.pendingEdits)
    }

    func testRecoveryStartingDuringReloadCannotDiscardTheExistingDraft() async throws {
        let setup = try await makeLocalInteropSetup()
        let reference = setup.vm.databaseReference
        setup.vm.lock()
        let gate = InFlightSaveGate()
        let vm = try makeViewModel(reference: reference, reloadOperation: { reference, key in
            let bytes = try Data(contentsOf: setup.url)
            let sessionKey = SymmetricKey(size: .bits256)
            let parsed = try await Task.detached {
                try KDBXParser.parse(data: bytes, compositeKey: key, sessionKey: sessionKey, kdfPolicy: .mainApp)
            }.value
            await gate.parkFirstCall()
            return DatabaseViewModel.ReloadedDatabase(reference: reference, rootGroup: parsed.rootGroup,
                meta: parsed.meta, formatVersion: parsed.header.formatVersion, sessionKey: sessionKey,
                openTimeSHA512: FileDigest.sha512(bytes), binaryPool: BinaryPool(rawFields: parsed.header.innerHeaderBinaryFields),
                encryptedSnapshot: bytes)
        })
        defer { vm.lock() }
        await vm.unlock(password: "interop epoch key", keyFileData: Data(repeating: 0x4A, count: 32))
        XCTAssertEqual(vm.state, .unlocked)
        try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
            draft: EntryDraftPayload(title: "Retain Across Reload Read", password: "keep")))
        let draft = try XCTUnwrap(vm.draft)
        let reload = Task { try await vm.reloadDiscardingDraft() }
        do {
            try await gate.firstCallStarted(for: reload)
            let bytes = try Data(contentsOf: setup.url)
            let source = try PendingLocalSaveStore.prepareSource(bytes, for: reference.id,
                masterKeyChangedAt: reference.lastMasterKeyChangeAt, baseCacheSHA512: FileDigest.sha512(bytes))
            await gate.releaseFirstCall()
            do { try await reload.value; XCTFail("Recovery that arrived during the read must prevent draft discard") }
            catch { XCTAssertTrue(error is PendingLocalSaveStore.OwnershipError) }
            XCTAssertEqual(vm.state, .unlocked)
            XCTAssertEqual(vm.draft?.pendingEdits, draft.pendingEdits)
            XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Retain Across Reload Read" } == true)
            XCTAssertTrue(vm.pendingUploadMergeFailure?.offersLocalRecovery == true)
            let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
            XCTAssertTrue(recovery.needsRecovery)
            XCTAssertEqual(recovery.entries.count, 1)
            XCTAssertEqual(try PendingLocalSaveStore.export(source.receipt, for: reference.id), bytes)
        } catch {
            await gate.releaseFirstCall()
            _ = await reload.result
            throw error
        }
    }

    func testKnownUnconfirmedOrdinaryCommitsAllowDistinctExplicitSavesWithoutSourcesOrResend() async throws {
        for afterRekey in [false, true] {
            let setup: LocalInteropSetup
            if afterRekey { setup = try await makeLocalInteropSetup(unconfirmed: true) }
            else {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("explicit-ordinary.kdbx")
                let original = try Data(contentsOf: fixtureURL())
                try original.write(to: url)
                let reference = try DatabaseListStore.add(url: url)
                let effects = OSAllocatedUnfairLock(initialState: (crypto: 0, replace: 0, exports: 0))
                let live = LocalDatabaseSaver.Environment.live
                let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
                    var environment = live
                    environment.cacheDatabaseCopy = { try TestDatabaseSupport.cacheLocalSnapshotDiagnosingFailure($0, for: $1) }
                    environment.encryptDraft = { draft, key, header, policy in
                        effects.withLock { $0.crypto += 1 }; return try live.encryptDraft(draft, key, header, policy)
                    }
                    environment.replaceFileAtomically = { bytes, target, baseline, authorization in
                        effects.withLock { $0.replace += 1 }
                        var io = LocalDatabaseSaver.ReplacementIO()
                        io.synchronize = { _ in throw POSIXError(.EACCES) }
                        return try LocalDatabaseSaver.replaceFileAtomically(bytes, at: target, expectedSHA512: baseline, authorization: authorization, io: io)
                    }
                    return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                        openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                        newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
                })
                await vm.unlock(password: fixturePassword)
                setup = LocalInteropSetup(vm: vm, url: url, original: original, prior: original, effects: effects)
            }
            defer { setup.vm.lock() }
            let association = setup.vm.databaseReference
            var operations = Set<UUID>()
            for index in 1...3 {
                try setup.vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(setup.vm.rootGroup)),
                    draft: EntryDraftPayload(title: "Distinct Explicit \(index)", password: "kept")))
                do { try await setup.vm.save(); XCTFail("Each distinct operation reports its own target warning") }
                catch { XCTAssertTrue(error is SaveDurabilityWarning) }
                let owner = try PendingLocalSaveStore.recovery(for: association.id)
                let admission = try XCTUnwrap(owner.admission)
                XCTAssertEqual(admission.purpose, .ordinarySave)
                XCTAssertTrue(admission.sources.isEmpty)
                XCTAssertTrue(owner.entries.isEmpty)
                XCTAssertTrue(operations.insert(admission.operationID).inserted)
                let installed = try Data(contentsOf: setup.url)
                XCTAssertEqual(admission.knownTarget?.snapshot.sha512, FileDigest.sha512(installed))
                XCTAssertFalse(admission.knownTarget?.isConfirmed == true)
                XCTAssertEqual(setup.vm.openTimeSHA512, FileDigest.sha512(installed))
                XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: association)), installed)
                XCTAssertEqual(setup.vm.databaseReference.lastMasterKeyChangeAt, association.lastMasterKeyChangeAt)
                XCTAssertEqual(setup.vm.databaseReference.keyFileBookmarkData, association.keyFileBookmarkData)
                XCTAssertEqual(setup.vm.databaseReference.keyFileFilename, association.keyFileFilename)
                try await setup.vm.save()
                await setup.vm.mergePendingLocalSaves()
                XCTAssertEqual(setup.effects.withLock { $0.crypto }, index + (afterRekey ? 1 : 0))
                XCTAssertEqual(setup.effects.withLock { $0.replace }, index + (afterRekey ? 1 : 0))
            }
            let parsed = try KDBXParser.parse(data: Data(contentsOf: setup.url), compositeKey: XCTUnwrap(setup.vm.compositeKey), sessionKey: XCTUnwrap(setup.vm.sessionKey))
            for index in 1...3 { XCTAssertTrue(parsed.allEntries.contains { $0.title == "Distinct Explicit \(index)" }) }
        }
    }

    func testAppLateOldReadCannotPublishKeysAfterAnotherSessionRekeysAndRetires() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let initialURL = folder.appendingPathComponent("late-app-read.kdbx")
        let url = folder.appendingPathComponent("moved-late-app-read.kdbx")
        let original = try Data(contentsOf: fixtureURL())
        try original.write(to: initialURL)
        var reference = try DatabaseListStore.add(url: initialURL)
        try FileManager.default.moveItem(at: initialURL, to: url)
        reference.legacyKeychainFilename = "late-app-legacy-\(UUID().uuidString).kdbx"
        DatabaseListStore.testUpsert(reference)
        let gate = InFlightSaveGate()
        let stored = OSAllocatedUnfairLock(initialState: Optional<SymmetricKey>.none)
        let lateCalls = OSAllocatedUnfairLock(initialState: 0)
        let old = DatabaseViewModel(databaseReference: reference, localDatabaseReadOperation: { reference in
            let read = try await DatabaseViewModel.readLocalDatabase(reference: reference,
                resolveBookmark: { _ in (url, true) })
            await gate.parkFirstCall()
            return read
        }, localReadKeyPersistOperation: { keys, _, _ in
            lateCalls.withLock { $0 += 1 }; stored.withLock { $0 = keys.storedKey }; return true
        })
        let oldUnlock = Task { await old.unlock(password: fixturePassword) }
        do {
            try await gate.firstCallStarted(for: oldUnlock)
            let fresh = DatabaseViewModel(databaseReference: reference, localReadKeyPersistOperation: { _, _, _ in false },
                expressUnlockKeySaveOperation: { _, _ in }, storedKeyPresenceCheck: { _ in true },
                storedKeyStoreOperation: { key, _ in stored.withLock { $0 = key } })
            defer { old.lock(); fresh.lock() }
            await fresh.unlock(password: fixturePassword)
            try await fresh.changeMasterKey(newPassword: "new app publication key", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            let newKey = KDBXCrypto.compositeKey(password: "new app publication key")
            XCTAssertEqual(stored.withLock { $0 }, newKey)
            XCTAssertNil(try PendingLocalSaveStore.recovery(for: reference.id).keyEvidence)
            await gate.releaseFirstCall()
            await oldUnlock.value
            XCTAssertEqual(old.state, .unlocked)
            XCTAssertNotNil(old.rootGroup)
            XCTAssertEqual(old.openTimeSHA512, FileDigest.sha512(original))
            XCTAssertEqual(lateCalls.withLock { $0 }, 0)
            XCTAssertEqual(old.databaseReference.bookmarkData, reference.bookmarkData,
                "The rejected late action cannot apply even its own earlier renewal after a different epoch wins")
            XCTAssertEqual(old.databaseReference.lastMasterKeyChangeAt, reference.lastMasterKeyChangeAt)
            XCTAssertEqual(stored.withLock { $0 }, newKey)
            let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            XCTAssertNil(current.legacyKeychainFilename)
            try original.write(to: url, options: .atomic)
            let restored = DatabaseViewModel(databaseReference: current, localPublicationFailure: { stage, error in
                TestDatabaseSupport.reportLocalPublicationFailure(stage, error, reference: current)
            }, localReadKeyPersistOperation: { keys, _, _ in
                stored.withLock { $0 = keys.storedKey }; return true
            })
            defer { restored.lock() }
            await restored.unlock(password: fixturePassword)
            XCTAssertEqual(restored.state, .unlocked)
            XCTAssertEqual(stored.withLock { $0 }, KDBXCrypto.compositeKey(password: fixturePassword))
        } catch {
            await gate.releaseFirstCall()
            _ = await oldUnlock.result
            throw error
        }
    }

    func testOrdinaryIndeterminateSaveRetainsAdmissionAcrossEditsAndColdSessionWithoutResend() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ordinary-unknown.kdbx")
        let original = try Data(contentsOf: fixtureURL())
        try original.write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let effects = OSAllocatedUnfairLock(initialState: (crypto: 0, replace: 0))
        let live = LocalDatabaseSaver.Environment.live
        let operation: DatabaseViewModel.LocalSaveOperation = { draft, reference, key, hash, reconciled, newKey, settings in
            var environment = live
            environment.encryptDraft = { draft, key, header, policy in
                effects.withLock { $0.crypto += 1 }; return try live.encryptDraft(draft, key, header, policy)
            }
            environment.replaceFileAtomically = { _, _, _, _ in
                effects.withLock { $0.replace += 1 }
                throw CocoaError(.fileWriteUnknown)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        }
        let first = try makeViewModel(reference: reference, localSaveOperation: operation)
        defer { first.lock() }
        await first.unlock(password: fixturePassword)
        let root = TestDatabaseSupport.visibleRootGroupID(in: try XCTUnwrap(first.rootGroup))
        try first.applyEntryEdit(.createEntry(parentGroupID: root, draft: EntryDraftPayload(title: "Unknown First Write", password: "one")))
        do { try await first.save(); XCTFail("Opaque effect requires terminal unknown warning") }
        catch { XCTAssertTrue(error is SaveUnknownOutcomeWarning) }
        let retained = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertEqual(retained.admission?.purpose, .ordinarySave)
        XCTAssertTrue(retained.needsRecovery)
        XCTAssertNil(retained.keyEvidence)
        XCTAssertTrue(retained.entries.isEmpty)
        try first.applyEntryEdit(.createEntry(parentGroupID: root, draft: EntryDraftPayload(title: "New Edit After Unknown", password: "two")))
        await first.saveHandlingError()
        XCTAssertTrue(first.isDirty)
        #if os(iOS)
        XCTAssertTrue(DatabaseDetailsView(reference: reference, sessionViewModel: first).showsLocalDraftExport)
        #else
        XCTAssertTrue(MacDatabaseSettingsModel(reference: reference, session: first).showsLocalDraftExport)
        #endif
        let exported = try await first.makeLocalRecoveryExport()
        let reopened = try KDBXParser.parse(data: exported.data, compositeKey: XCTUnwrap(first.compositeKey), sessionKey: XCTUnwrap(first.sessionKey))
        XCTAssertTrue(reopened.allEntries.contains { $0.title == "Unknown First Write" })
        XCTAssertTrue(reopened.allEntries.contains { $0.title == "New Edit After Unknown" })
        let cold = try makeViewModel(reference: reference, localSaveOperation: operation)
        defer { cold.lock() }
        await cold.unlock(password: fixturePassword)
        XCTAssertEqual(cold.state, .unlocked, "Valid ciphertext remains readable")
        try cold.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(cold.rootGroup)),
            draft: EntryDraftPayload(title: "Cold Session Edit", password: "three")))
        await cold.saveHandlingError()
        XCTAssertEqual(effects.withLock { $0.crypto }, 1)
        XCTAssertEqual(effects.withLock { $0.replace }, 1)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try PendingLocalSaveStore.recovery(for: reference.id).admission, retained.admission)
        XCTAssertEqual(try PendingLocalSaveStore.discard(retained), .resolved)
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertTrue(first.isDirty)
        XCTAssertTrue(cold.isDirty)
    }

    func testLateRekeyReceiptCannotPublishKeysAfterAnotherSessionRecoversAndRekeys() async throws {
        let reference = try DatabaseListStore.add(url: fixtureURL())
        let gate = InFlightSaveGate()
        let keys = OSAllocatedUnfairLock(initialState: (composite: try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil), express: Optional<ExpressUnlockKey>.none, writes: 0))
        let crypto = OSAllocatedUnfairLock(initialState: 0)
        let live = LocalDatabaseSaver.Environment.live
        let save: DatabaseViewModel.LocalSaveOperation = { draft, ref, key, sha, reconciled, newKey, settings in
            var environment = live
            environment.encryptDraft = { draft, key, header, policy in
                crypto.withLock { $0 += 1 }
                return try live.encryptDraft(draft, key, header, policy)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        }
        let makeSession: @MainActor (DatabaseReference, Bool) throws -> DatabaseViewModel = { ref, pauses in
            DatabaseViewModel(databaseReference: ref, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
                let result = try await save(draft, ref, key, sha, reconciled, newKey, settings)
                if pauses { await gate.parkFirstCall() }
                return result
            }, localReadKeyPersistOperation: { _, _, _ in false }, expressUnlockKeySaveOperation: { key, _ in
                keys.withLock { $0.express = key; $0.writes += 1 }
            }, storedKeyPresenceCheck: { _ in true }, storedKeyStoreOperation: { key, _ in
                keys.withLock { $0.composite = key; $0.writes += 1 }
            }, storedKeyDeleteOperation: { _ in XCTFail("A stale callback must not delete current keys") })
        }
        let first = try makeSession(reference, true)
        defer { first.lock() }
        await first.unlock(password: fixturePassword)
        let pendingA = Task { try await first.changeMasterKey(newPassword: "key A", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
        do {
            try await gate.firstCallStarted(for: pendingA)
            let snapshotA = try PendingLocalSaveStore.recovery(for: reference.id)
            XCTAssertNotNil(snapshotA.admission)
            XCTAssertEqual(try LocalDatabaseSaver.confirmInstalledKeyChange(for: reference, snapshot: snapshotA), .resolved)
            let referenceA = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            let second = try makeSession(referenceA, false)
            defer { second.lock() }
            await second.unlock(password: "key A")
            XCTAssertEqual(second.state, .unlocked)
            try await second.changeMasterKey(newPassword: "key B", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            XCTAssertNil(try PendingLocalSaveStore.recovery(for: reference.id).keyEvidence)
            second.draft = try makeDirtyDraft(from: second, entryTitle: "B has a current express key")
            try await second.save()
            let currentKeys = keys.withLock { $0 }
            XCTAssertEqual(currentKeys.composite, try KDBXCrypto.compositeKey(password: "key B", keyFileData: nil))
            XCTAssertNotNil(currentKeys.express)
            let referenceB = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            let bytesB = try Data(contentsOf: fixtureURL())
            await gate.releaseFirstCall()
            do { try await pendingA.value; XCTFail("A receipt no longer owns key publication") }
            catch { XCTAssertEqual((error as? SaveAssociationWarning)?.reason, .authorityChanged) }
            XCTAssertEqual(keys.withLock { $0.composite }, currentKeys.composite)
            XCTAssertEqual(keys.withLock { $0.express }, currentKeys.express)
            XCTAssertEqual(keys.withLock { $0.writes }, currentKeys.writes)
            XCTAssertEqual(DatabaseListStore.databases.first { $0.id == reference.id }, referenceB)
            XCTAssertEqual(try Data(contentsOf: fixtureURL()), bytesB)
            XCTAssertEqual(crypto.withLock { $0 }, 3)
        } catch {
            await gate.releaseFirstCall()
            _ = await pendingA.result
            throw error
        }
    }

    func testLateRekeyReceiptCannotPublishKeysAfterSameEpochRetirementAndInPlaceRestore() async throws {
        for settlesBeforeRestore in [false, true] {
            let url = try makeRelinkTarget(copying: fixtureURL())
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let original = try Data(contentsOf: url)
            let reference = try DatabaseListStore.add(url: url)
            let gate = InFlightSaveGate()
            let receiptA = OSAllocatedUnfairLock(initialState: Optional<PendingLocalSaveStore.CommitReceipt>.none)
            let keys = OSAllocatedUnfairLock(initialState: (composite: try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil), express: Optional<ExpressUnlockKey>.none, writes: 0))
            let effects = OSAllocatedUnfairLock(initialState: (crypto: 0, replace: 0))
            let live = LocalDatabaseSaver.Environment.live
            let makeSession: @MainActor (DatabaseReference, Bool, Bool) -> DatabaseViewModel = { ref, pauses, publishesRead in
                DatabaseViewModel(databaseReference: ref, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
                    var environment = live
                    environment.encryptDraft = { draft, key, header, policy in
                        effects.withLock { $0.crypto += 1 }
                        return try live.encryptDraft(draft, key, header, policy)
                    }
                    environment.replaceFileAtomically = { bytes, target, baseline, authorization in
                        effects.withLock { $0.replace += 1 }
                        return try live.replaceFileAtomically(bytes, target, baseline, authorization)
                    }
                    let result = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                        openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                        newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
                    if pauses {
                        guard case .saved(_, _, let receipt) = result else { throw SaveError.saveContextUnavailable }
                        receiptA.withLock { $0 = receipt }
                        await gate.parkFirstCall()
                    }
                    return result
                }, localReadKeyPersistOperation: { parsedKeys, _, _ in
                    guard publishesRead else { return false }
                    keys.withLock { $0.composite = parsedKeys.storedKey; $0.express = parsedKeys.expressKey; $0.writes += 1 }
                    return true
                }, expressUnlockKeySaveOperation: { key, _ in
                    keys.withLock { $0.express = key; $0.writes += 1 }
                }, storedKeyPresenceCheck: { _ in true }, storedKeyStoreOperation: { key, _ in
                    keys.withLock { $0.composite = key; $0.writes += 1 }
                }, storedKeyDeleteOperation: { _ in XCTFail("An obsolete completion cannot delete current keys") })
            }
            let first = makeSession(reference, true, true)
            defer { first.lock() }
            await first.unlock(password: fixturePassword)
            XCTAssertEqual(first.state, .unlocked)
            XCTAssertNotNil(keys.withLock { $0.express })
            let completionA = Task { try await first.changeMasterKey(newPassword: "same epoch key A", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
            do {
                try await gate.firstCallStarted(for: completionA)
                let installedA = try XCTUnwrap(receiptA.withLock { $0 })
                XCTAssertEqual(try Data(contentsOf: url), installedA.encryptedSnapshot)
                if settlesBeforeRestore {
                    let snapshot = try PendingLocalSaveStore.recovery(for: reference.id)
                    XCTAssertEqual(try LocalDatabaseSaver.confirmInstalledKeyChange(for: reference, snapshot: snapshot), .resolved)
                    let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
                    let second = makeSession(current, false, false)
                    defer { second.lock() }
                    await second.unlock(password: "same epoch key A")
                    XCTAssertEqual(second.state, .unlocked)
                    second.draft = try makeDirtyDraft(from: second, entryTitle: "Durable ordinary save retires A")
                    try await second.save()
                    let retired = try PendingLocalSaveStore.recovery(for: reference.id)
                    XCTAssertNil(retired.keyEvidence)
                    XCTAssertNil(retired.admission)
                }
                let beforeRestore = try PendingLocalSaveStore.targetIdentity(at: url)
                if !settlesBeforeRestore { XCTAssertEqual(beforeRestore, installedA.installedTarget) }
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: original)
                try handle.synchronize()
                try handle.close()
                XCTAssertEqual(try PendingLocalSaveStore.targetIdentity(at: url), beforeRestore, "Restore must retain the same inode")
                XCTAssertEqual(try Data(contentsOf: url), original)
                let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
                let fresh = makeSession(current, false, true)
                defer { fresh.lock() }
                let writesBeforeRead = keys.withLock { $0.writes }
                await fresh.unlock(password: fixturePassword)
                XCTAssertEqual(fresh.state, .unlocked, "Fresh restored ciphertext remains readable")
                XCTAssertEqual(fresh.compositeKey, try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil))
                if settlesBeforeRestore {
                    XCTAssertEqual(keys.withLock { $0.writes }, writesBeforeRead + 1, "Retirement permits fresh read publication under main semantics")
                }
                let currentKeys = keys.withLock { $0 }
                XCTAssertEqual(currentKeys.composite, try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil))
                XCTAssertNotNil(currentKeys.express)
                let currentReference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
                await gate.releaseFirstCall()
                do { try await completionA.value; XCTFail("A's ciphertext is no longer the current target") }
                catch { XCTAssertEqual((error as? SaveAssociationWarning)?.reason, .authorityChanged) }
                XCTAssertEqual(keys.withLock { $0.composite }, currentKeys.composite)
                XCTAssertEqual(keys.withLock { $0.express }, currentKeys.express)
                XCTAssertEqual(keys.withLock { $0.writes }, currentKeys.writes)
                XCTAssertEqual(DatabaseListStore.databases.first { $0.id == reference.id }, currentReference)
                XCTAssertEqual(try Data(contentsOf: url), original)
                XCTAssertEqual(effects.withLock { $0.crypto }, settlesBeforeRestore ? 2 : 1)
                XCTAssertEqual(effects.withLock { $0.replace }, settlesBeforeRestore ? 2 : 1)
                if settlesBeforeRestore {
                    let final = try PendingLocalSaveStore.recovery(for: reference.id)
                    XCTAssertNil(final.keyEvidence)
                    XCTAssertNil(final.admission)
                } else {
                    XCTAssertEqual(try PendingLocalSaveStore.recovery(for: reference.id).admission?.operationID, installedA.operationID)
                }
            } catch {
                await gate.releaseFirstCall()
                _ = await completionA.result
                throw error
            }
        }
    }

    func testLocalRekeyCannotUseCloudErrorAsKeyPublicationAuthority() async throws {
        let reference = try DatabaseListStore.add(url: fixtureURL())
        let original = try Data(contentsOf: fixtureURL())
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let vm = DatabaseViewModel(databaseReference: reference, localSaveOperation: { _, _, _, _, _, _, _ in
            throw SaveError.rekeyAppliedRemotely
        }, localReadKeyPersistOperation: { _, _, _ in false }, expressUnlockKeySaveOperation: { _, _ in
            writes.withLock { $0 += 1 }
        }, storedKeyPresenceCheck: { _ in true }, storedKeyStoreOperation: { _, _ in
            writes.withLock { $0 += 1 }
        }, storedKeyDeleteOperation: { _ in writes.withLock { $0 += 1 } })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        let openedKey = vm.compositeKey
        let currentReference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        do { try await vm.changeMasterKey(newPassword: "not installed", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil); XCTFail("A local callback cannot claim a remote rekey") }
        catch { guard case SaveError.rekeyAppliedRemotely = error else { return XCTFail("Unexpected error: \(error)") } }
        XCTAssertEqual(writes.withLock { $0 }, 0)
        XCTAssertEqual(vm.compositeKey, openedKey)
        XCTAssertEqual(DatabaseListStore.databases.first { $0.id == reference.id }, currentReference)
        XCTAssertEqual(try Data(contentsOf: fixtureURL()), original)
    }

    func testKeyPublicationProviderWaitTimeoutCancelAndClaimDoNotBlockSecretLockOrAuthorizeLateEffects() async throws {
        for phase in 0..<6 {
            let url = try makeRelinkTarget(copying: fixtureURL())
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let reference = try DatabaseListStore.add(url: url)
            let pause = KeyPublicationPause()
            let effects = OSAllocatedUnfairLock(initialState: (crypto: 0, replace: 0, keys: 0, stored: Optional<SymmetricKey>.none))
            let coordinates = OSAllocatedUnfairLock(initialState: 0)
            let completions = OSAllocatedUnfairLock(initialState: 0)
            let live = LocalDatabaseSaver.Environment.live
            let native = DatabaseListStore.KeyCommitPublicationIO()
            var io = native
            io.coordinate = { target, registry, accessor in
                XCTAssertFalse(Thread.isMainThread)
                let call = coordinates.withLock { $0 += 1; return $0 }
                if (phase < 2 && call == 1) || (phase == 4 && call == 2) { try pause.wait() }
                try native.coordinate(target, registry, accessor)
            }
            if phase == 2 { io.beforeEffect = { try pause.wait() } }
            if phase == 5 { io.read = { target in try pause.wait(); return try native.read(target) } }
            io.didFinish = {
                let call = completions.withLock { $0 += 1; return $0 }
                if call == (phase == 4 ? 2 : 1) { pause.finished.fulfill() }
            }
            let vm = DatabaseViewModel(databaseReference: reference, keyCommitPublicationIO: io,
                keyCommitPublicationTimeout: .seconds(1), localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
                    var environment = live
                    environment.encryptDraft = { draft, key, header, policy in
                        effects.withLock { $0.crypto += 1 }; return try live.encryptDraft(draft, key, header, policy)
                    }
                    environment.replaceFileAtomically = { data, target, baseline, authorization in
                        effects.withLock { $0.replace += 1 }
                        return try live.replaceFileAtomically(data, target, baseline, authorization)
                    }
                    return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                        openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                        newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
                }, localReadKeyPersistOperation: { _, _, _ in false }, expressUnlockKeySaveOperation: { _, _ in
                    XCTAssertFalse(Thread.isMainThread)
                    effects.withLock { $0.keys += 1 }
                }, storedKeyPresenceCheck: { _ in true }, storedKeyStoreOperation: { key, _ in
                    XCTAssertFalse(Thread.isMainThread)
                    if phase == 3 { try pause.wait() }
                    effects.withLock { $0.keys += 1; $0.stored = key }
                }, storedKeyDeleteOperation: { _ in XCTFail("No failed store was injected") })
            defer { vm.lock(); pause.resume() }
            await vm.unlock(password: fixturePassword)
            let action = Task { try await vm.changeMasterKey(newPassword: "provider key A", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
            await fulfillment(of: [pause.entered], timeout: 15)
            XCTAssertLessThan(pause.elapsedSinceEntry, .seconds(1), "The paused worker must not occupy MainActor")
            let heartbeat = expectation(description: "MainActor heartbeat")
            Task { @MainActor in heartbeat.fulfill() }
            await fulfillment(of: [heartbeat], timeout: 0.5)
            if phase == 0 || phase == 1 || phase == 4 || phase == 5 {
                let start = ContinuousClock.now
                XCTAssertTrue(DatabaseListStore.databases.contains { $0.id == reference.id })
                XCTAssertLessThan(start.duration(to: .now), .seconds(1), "Provider waits must not retain list lock")
            }
            if phase == 1 { action.cancel() }
            if phase == 5 { vm.lock(); pause.resume() }
            do { try await action.value; XCTFail("Interrupted fence must be terminal, never normal completion") }
            catch { XCTAssertEqual((error as? SaveAssociationWarning)?.reason, .authorityChanged) }
            let lockStarted = ContinuousClock.now
            vm.lock()
            XCTAssertLessThan(lockStarted.duration(to: .now), .seconds(1), "Secret lock does not join provider/Keychain IO")
            XCTAssertEqual(vm.state, .locked)
            XCTAssertNil(vm.sessionKey)
            XCTAssertNil(vm.compositeKey)
            XCTAssertNil(vm.authenticatedLocalCiphertext)
            let beforeJoin = effects.withLock { $0 }
            XCTAssertEqual(beforeJoin.keys, phase == 3 ? 1 : (phase == 4 ? 2 : 0))
            pause.resume()
            await fulfillment(of: [pause.finished], timeout: 6)
            let afterJoin = effects.withLock { $0 }
            XCTAssertEqual(afterJoin.keys, phase == 3 || phase == 4 ? 2 : 0)
            XCTAssertEqual(afterJoin.crypto, 1)
            XCTAssertEqual(afterJoin.replace, 1)
            let expected = try KDBXCrypto.compositeKey(password: "provider key A", keyFileData: nil)
            XCTAssertEqual(afterJoin.stored, phase == 3 || phase == 4 ? expected : nil)
            _ = try KDBXParser.parse(data: Data(contentsOf: url), compositeKey: expected, sessionKey: SymmetricKey(size: .bits256))
            let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
            if phase == 4 { XCTAssertNil(recovery.admission) }
            else { XCTAssertNotNil(recovery.admission, "Timeout/cancel does not release the committed save's owner") }
            XCTAssertEqual(vm.state, .locked, "A late worker never restores session secrets")
        }
    }

    func testKeyPublicationTryListContentionRejectsWithoutWaitingOrDeadlock() async throws {
        let reference = try DatabaseListStore.add(url: fixtureURL())
        let pause = KeyPublicationPause()
        let holder = KeyPublicationPause()
        let effects = OSAllocatedUnfairLock(initialState: 0)
        let native = DatabaseListStore.KeyCommitPublicationIO()
        var io = native
        io.read = { url in try pause.wait(); return try native.read(url) }
        io.didFinish = { pause.finished.fulfill() }
        let vm = DatabaseViewModel(databaseReference: reference, keyCommitPublicationIO: io,
            keyCommitPublicationTimeout: .seconds(2), localReadKeyPersistOperation: { _, _, _ in false },
            expressUnlockKeySaveOperation: { _, _ in effects.withLock { $0 += 1 } },
            storedKeyPresenceCheck: { _ in true }, storedKeyStoreOperation: { _, _ in effects.withLock { $0 += 1 } })
        defer { vm.lock(); pause.resume(); holder.resume() }
        await vm.unlock(password: fixturePassword)
        let action = Task { try await vm.changeMasterKey(newPassword: "contended key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
        await fulfillment(of: [pause.entered], timeout: 15)
        let ownsList = Task.detached {
            defer { holder.finished.fulfill() }
            try DatabaseListStore.withLocalCacheReference(reference, allowNewReference: false) { try holder.wait() }
        }
        await fulfillment(of: [holder.entered], timeout: 2)
        let start = ContinuousClock.now
        pause.resume()
        do { try await action.value; XCTFail("Busy try-list cannot publish") }
        catch { XCTAssertEqual((error as? SaveAssociationWarning)?.reason, .authorityChanged) }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1), "A busy list must not fall back to blocking acquisition")
        await fulfillment(of: [pause.finished], timeout: 0.5)
        XCTAssertEqual(effects.withLock { $0 }, 0)
        vm.lock()
        XCTAssertNil(vm.sessionKey)
        holder.resume()
        await fulfillment(of: [holder.finished], timeout: 6)
        try await ownsList.value
        XCTAssertNotNil(try PendingLocalSaveStore.recovery(for: reference.id).admission)
    }

    func testNewUnlockInvalidatesOldRekeyActionBeforeAnyPublicationWorkerIsCreated() async throws {
        let reference = try DatabaseListStore.add(url: fixtureURL())
        let gate = InFlightSaveGate()
        let effects = OSAllocatedUnfairLock(initialState: (io: 0, keys: 0))
        var io = DatabaseListStore.KeyCommitPublicationIO()
        io.resolve = { _ in effects.withLock { $0.io += 1 }; return nil }
        let vm = DatabaseViewModel(databaseReference: reference, keyCommitPublicationIO: io, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
            let result = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings)
            await gate.parkFirstCall()
            return result
        }, localReadKeyPersistOperation: { _, _, _ in false }, expressUnlockKeySaveOperation: { _, _ in
            effects.withLock { $0.keys += 1 }
        }, storedKeyPresenceCheck: { _ in true }, storedKeyStoreOperation: { _, _ in effects.withLock { $0.keys += 1 } })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        let oldAction = Task { try await vm.changeMasterKey(newPassword: "opened new session", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
        do {
            try await gate.firstCallStarted(for: oldAction)
            vm.lock()
            await vm.unlock(password: "opened new session")
            XCTAssertEqual(vm.state, .unlocked)
            let newSessionKey = vm.sessionKey
            await gate.releaseFirstCall()
            do { try await oldAction.value; XCTFail("Old action cannot mint a permit for this new session") }
            catch { XCTAssertEqual((error as? SaveAssociationWarning)?.reason, .authorityChanged) }
            XCTAssertEqual(effects.withLock { $0.io }, 0)
            XCTAssertEqual(effects.withLock { $0.keys }, 0)
            XCTAssertEqual(vm.sessionKey, newSessionKey)
            XCTAssertEqual(vm.state, .unlocked)
            XCTAssertNotNil(try PendingLocalSaveStore.recovery(for: reference.id).admission)
        } catch {
            await gate.releaseFirstCall()
            _ = await oldAction.result
            throw error
        }
    }

    func testClosedKeyPublicationPermitRejectsBeforeProviderWorkerEffects() async throws {
        let reference = try DatabaseListStore.add(url: fixtureURL())
        let receipt = OSAllocatedUnfairLock(initialState: Optional<PendingLocalSaveStore.CommitReceipt>.none)
        let counts = OSAllocatedUnfairLock(initialState: (saver: 0, io: 0, keys: 0))
        let gate = InFlightSaveGate()
        let vm = DatabaseViewModel(databaseReference: reference, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
            counts.withLock { $0.saver += 1 }
            let result = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings)
            guard case .saved(_, _, let actual) = result else { throw SaveError.saveContextUnavailable }
            receipt.withLock { $0 = actual }
            await gate.parkFirstCall()
            return result
        }, localReadKeyPersistOperation: { _, _, _ in false }, expressUnlockKeySaveOperation: { _, _ in },
            storedKeyPresenceCheck: { _ in false })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        let action = Task { try await vm.changeMasterKey(newPassword: "closed permit key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil) }
        do {
            try await gate.firstCallStarted(for: action)
            let actual = try XCTUnwrap(receipt.withLock { $0 })
            let permit = DatabaseListStore.KeyCommitPublicationPermit(actionID: UUID(), lockCycleID: vm.lockCycleID)
            permit.close()
            XCTAssertEqual(permit.state, .closed)
            var io = DatabaseListStore.KeyCommitPublicationIO()
            io.resolve = { _ in counts.withLock { $0.io += 1 }; return nil }
            let finished = expectation(description: "closed permit worker joined")
            let closedIO = io
            let rejected = Task.detached {
                defer { finished.fulfill() }
                try DatabaseListStore.withLocalKeyCommitPublication(for: reference, receipt: actual, permit: permit, io: closedIO) {
                    counts.withLock { $0.keys += 1 }
                }
            }
            await fulfillment(of: [finished], timeout: 3)
            do { try await rejected.value; XCTFail("Closed permission cannot be claimed") }
            catch { XCTAssertEqual(error as? PendingLocalSaveStore.OwnershipError, .recoveryRequired) }
            XCTAssertEqual(counts.withLock { $0.io }, 0)
            XCTAssertEqual(counts.withLock { $0.keys }, 0)
            XCTAssertEqual(permit.state, .closed)
            XCTAssertFalse(permit.claim())
            await gate.releaseFirstCall()
            try await action.value
            XCTAssertEqual(counts.withLock { $0.saver }, 1)
        } catch {
            await gate.releaseFirstCall()
            _ = await action.result
            throw error
        }
    }

    func testInitialAdmissionWarningCompletesSettingsFormWithoutASecondInvocation() async throws {
        for postAccessor in [false, true] {
            let url = try makeRelinkTarget(copying: fixtureURL())
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let reference = try DatabaseListStore.add(url: url)
            let original = try Data(contentsOf: url)
            let counts = OSAllocatedUnfairLock(initialState: (saver: 0, crypto: 0))
            let live = LocalDatabaseSaver.Environment.live
            let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
                counts.withLock { $0.saver += 1 }
                var environment = live
                environment.encryptDraft = { draft, key, header, policy in
                    counts.withLock { $0.crypto += 1 }; return try live.encryptDraft(draft, key, header, policy)
                }
                if postAccessor {
                    environment.pendingLocalStorageIO.admissionCoordinationCompletion = { throw CocoaError(.fileWriteUnknown) }
                } else {
                    environment.pendingLocalStorageIO.fileIO = { _ in
                        var writer = DurableFileWriteIO()
                        writer.afterPublication = { _ in throw POSIXError(.EIO) }
                        return writer
                    }
                }
                return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                    openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                    newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
            })
            defer { vm.lock() }
            await vm.unlock(password: fixturePassword)
            let form = EncryptionSettingsViewModel(current: KDBXFileSummary(formatVersion: .kdbx4(minor: 0),
                cipher: .aes256CBC, isCompressed: true, keyDerivation: .aesKDF(rounds: 60_000))) { cipher, kdf, compressed in
                    try await vm.changeEncryptionSettings(cipher: cipher, keyDerivation: kdf, isCompressed: compressed)
                }
            form.isCompressed = false
            let first = await form.performChange()
            XCTAssertFalse(first)
            XCTAssertTrue(form.hasCompleted)
            XCTAssertNotNil(form.completedWarning)
            XCTAssertFalse(form.canSave)
            form.isCompressed = true
            let second = await form.performChange()
            XCTAssertFalse(second)
            XCTAssertEqual(counts.withLock { $0.saver }, 1)
            XCTAssertEqual(counts.withLock { $0.crypto }, 0)
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertNotNil(try PendingLocalSaveStore.recovery(for: reference.id).admission)
            XCTAssertEqual(vm.state, .unlocked)
        }
    }

    func testControlledDurableBookmarkRenewalUsesTheLocalWorkerForAuthenticatedKeysAndCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appendingPathComponent("old.kdbx")
        let moved = folder.appendingPathComponent("moved.kdbx")
        let bytes = try Data(contentsOf: fixtureURL())
        try bytes.write(to: old)
        let reference = try DatabaseListStore.add(url: old)
        try FileManager.default.moveItem(at: old, to: moved)
        let publications = OSAllocatedUnfairLock(initialState: [QuickUnlockKeys]())
        let vm = DatabaseViewModel(databaseReference: reference, localDatabaseReadOperation: { ref in
            try await DatabaseViewModel.readLocalDatabase(reference: ref, resolveBookmark: { _ in (moved, true) })
        }, localReadKeyPersistOperation: { keys, _, _ in
            XCTAssertFalse(Thread.isMainThread)
            publications.withLock { $0.append(keys) }
            return true
        }, quickUnlockKeyPersistOperation: { _, _, _ in XCTFail("A local read must not call the cloud persistence seam"); return false })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertEqual(publications.withLock { $0.count }, 1)
        XCTAssertEqual(publications.withLock { $0.first?.storedKey }, KDBXCrypto.compositeKey(password: fixturePassword))
        XCTAssertNotNil(publications.withLock { $0.first?.expressKey })
        XCTAssertNotEqual(vm.databaseReference.bookmarkData, reference.bookmarkData)
        XCTAssertEqual(vm.databaseReference.lastMasterKeyChangeAt, reference.lastMasterKeyChangeAt)
        XCTAssertEqual(vm.databaseReference.keyFileBookmarkData, reference.keyFileBookmarkData)
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), bytes)
        XCTAssertEqual(try Data(contentsOf: moved), bytes)
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        XCTAssertEqual(vm.databaseReference.bookmarkData, current.bookmarkData)
        try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
            draft: EntryDraftPayload(title: "Save After Own Renewal", password: "preserved")))
        try await vm.save()
        let saved = try Data(contentsOf: moved)
        let parsed = try KDBXParser.parse(data: saved, compositeKey: XCTUnwrap(vm.compositeKey),
            sessionKey: XCTUnwrap(vm.sessionKey), kdfPolicy: .mainApp)
        XCTAssertTrue(parsed.rootGroup.allEntries.contains { $0.title == "Save After Own Renewal" })
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: current)), saved)
        XCTAssertEqual(publications.withLock { $0.count }, 1)

    }

    func testLocalReadProviderPauseKeepsMainActorResponsiveAndRevokesPendingEffects() async throws {
        for interruption in ["lock", "cancel", "timeout"] {
            let reference = try makeReference()
            let entered = expectation(description: "read publication enters provider")
            let finished = expectation(description: "read publication worker joined")
            let returned = expectation(description: "unlock returns without waiting for provider")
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
            io.didFinish = { finished.fulfill() }
            let vm = DatabaseViewModel(databaseReference: reference, localReadPublicationIO: io,
                localReadPublicationTimeout: interruption == "timeout" ? .seconds(1) : .seconds(5),
                localReadKeyPersistOperation: { _, _, _ in effects.withLock { $0 += 1 }; return true })
            let unlock = Task { await vm.unlock(password: fixturePassword); returned.fulfill() }
            await fulfillment(of: [entered], timeout: 30)
            XCTAssertTrue(Thread.isMainThread)
            if interruption == "lock" { vm.lock() }
            if interruption == "cancel" { unlock.cancel() }
            await fulfillment(of: [returned], timeout: 7)
            if interruption == "lock" {
                XCTAssertEqual(vm.state, .locked)
                XCTAssertNil(vm.compositeKey)
                XCTAssertNil(vm.sessionKey)
            }
            release.signal()
            await fulfillment(of: [finished], timeout: 7)
            await unlock.value
            XCTAssertEqual(effects.withLock { $0 }, 0, interruption)
            XCTAssertNil(DatabaseListStore.databases.first { $0.id == reference.id }?.lastOpenedAt, interruption)
            vm.lock()
        }
    }

    func testRekeyDuringLocalReadPublicationDoesNotRestoreTheOldUnlockFactor() async throws {
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let setup = try await makeLocalInteropSetup(trace: trace)
        let reference = setup.vm.databaseReference
        setup.vm.lock()
        let entered = expectation(description: "old unlock publication paused before coordination")
        let joined = expectation(description: "old unlock worker finished")
        let cleanupJoined = XCTestExpectation(description: "cleanup observes old worker completion")
        let cleanupOpeningFinished = XCTestExpectation(description: "cleanup observes complete original unlock task")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let effects = OSAllocatedUnfairLock(initialState: 0)
        let live = DatabaseListStore.KeyCommitPublicationIO()
        let coordinateCalls = OSAllocatedUnfairLock(initialState: 0)
        var io = live
        io.coordinate = { target, registry, accessor in
            let first = coordinateCalls.withLock { $0 += 1; return $0 == 1 }
            if first {
                entered.fulfill()
                guard release.wait(timeout: .now() + 30) == .success else { throw CancellationError() }
            }
            try live.coordinate(target, registry, accessor)
        }
        io.didFinish = { joined.fulfill(); cleanupJoined.fulfill() }
        let vm = DatabaseViewModel(databaseReference: reference, localDatabaseReadOperation: { ref in
            let read = try await DatabaseViewModel.readLocalDatabase(reference: ref, resolveBookmark: { bookmark in
                guard let resolved = SecurityScopedBookmarkManager.resolveURL(from: bookmark) else { return nil }
                return (resolved.url, true)
            })
            XCTAssertNotNil(read.bookmarkRenewal, "The same-VM action must encounter its own actual durable renewal")
            trace.recordObservation("first-read renewalReceipt=\(read.bookmarkRenewal != nil) targetProof=\(read.sourceIdentity != nil)")
            return read
        }, localPublicationFailure: { trace.record($0, $1) }, localReadPublicationIO: io,
            localReadPublicationTimeout: .seconds(30), localReadKeyPersistOperation: { _, _, _ in
                effects.withLock { $0 += 1 }; return true
            })
        defer { vm.lock() }
        let openingFinished = expectation(description: "complete original unlock task")
        let opening = Task {
            defer { openingFinished.fulfill(); cleanupOpeningFinished.fulfill() }
            await vm.unlock(password: "interop epoch key", keyFileData: Data(repeating: 0x4A, count: 32))
        }
        var openingCompleted = false
        await fulfillment(of: [entered], timeout: 30)
        var phase = "rekey-after-old-read-entry"
        do {
            XCTAssertEqual(vm.state, .unlocked)
            XCTAssertEqual(vm.sessionKeyFileData, Data(repeating: 0x4A, count: 32))
            try await vm.changeMasterKey(newPassword: "factor removed", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            phase = "old-read-release-and-join"
            let newReference = vm.databaseReference
            let newKey = vm.compositeKey
            let newSHA = vm.openTimeSHA512
            XCTAssertNil(vm.sessionKeyFileData)
            release.signal()
            let completion = await XCTWaiter.fulfillment(of: [joined, openingFinished], timeout: 7)
            guard completion == .completed else {
                vm.lock(); opening.cancel(); release.signal()
                let cleanup = await XCTWaiter.fulfillment(of: [cleanupJoined, cleanupOpeningFinished], timeout: 7)
                guard cleanup == .completed else {
                    XCTFail("Original read task did not quiesce after lock/cancel/release; phase=normal-join timeout=7")
                    // Never tear down the shared store while this test's worker can still access it.
                    fatalError("Unquiesced original unlock test task")
                }
                await opening.value
                return XCTFail("Original worker/task completion missed the normal join deadline")
            }
            openingCompleted = true
            await opening.value
            XCTAssertEqual(vm.databaseReference, newReference)
            XCTAssertEqual(vm.compositeKey, newKey)
            XCTAssertEqual(vm.openTimeSHA512, newSHA)
            XCTAssertNil(vm.sessionKeyFileData, "The late unlock must not resurrect the removed key file")
            XCTAssertNil(vm.databaseReference.keyFileBookmarkData)
            XCTAssertNil(vm.databaseReference.keyFileFilename)
            XCTAssertEqual(effects.withLock { $0 }, 0)
            let form = MasterKeyChangeViewModel(currentKeyFileFilename: vm.databaseReference.keyFileFilename,
                currentKeyFileBookmarkData: vm.databaseReference.keyFileBookmarkData, sessionKeyFileData: vm.sessionKeyFileData,
                loadCurrentKeyFile: { XCTFail("There is no remaining key-file factor"); return nil },
                changeOperation: { password, data, bookmark, filename in
                    try await vm.changeMasterKey(newPassword: password, newKeyFileData: data,
                        newKeyFileBookmarkData: bookmark, newKeyFileFilename: filename)
                })
            XCTAssertFalse(form.hasEffectiveKeyFile)
            form.newPassword = "next form password"
            form.confirmPassword = "next form password"
            phase = "next-master-key-form"
            let changed = await form.performChange()
            XCTAssertTrue(changed)
            phase = "reopen-new-password"
            let reopened = DatabaseViewModel(databaseReference: vm.databaseReference, localReadKeyPersistOperation: { _, _, _ in false })
            await reopened.unlock(password: "next form password")
            XCTAssertEqual(reopened.state, .unlocked)
            XCTAssertNil(reopened.sessionKeyFileData)
            reopened.lock()
        } catch {
            let diagnostic = trace.failure(error, at: phase)
            XCTFail(diagnostic)
            vm.lock()
            opening.cancel()
            release.signal()
            if !openingCompleted {
                let cleanup = await XCTWaiter.fulfillment(of: [cleanupJoined, cleanupOpeningFinished], timeout: 7)
                guard cleanup == .completed else {
                    XCTFail("Original read task did not quiesce after lock/cancel/release; phase=error-join timeout=7")
                    // Never tear down the shared store while this test's worker can still access it.
                    fatalError("Unquiesced original unlock test task")
                }
                await opening.value
            }
            throw error
        }
    }

    func testClaimedLocalReadTimeoutIsUnconfirmedAndCannotRestoreSessionAfterLock() async throws {
        let reference = try makeReference()
        let entered = expectation(description: "keychain-only effect claimed")
        let returned = expectation(description: "unlock reports unconfirmed publication")
        let joined = expectation(description: "claimed worker joins")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let effects = OSAllocatedUnfairLock(initialState: 0)
        let phases = OSAllocatedUnfairLock(initialState: [String]())
        var io = DatabaseListStore.KeyCommitPublicationIO()
        io.didFinish = { joined.fulfill() }
        let vm = DatabaseViewModel(databaseReference: reference,
            localPublicationFailure: { phase, _ in phases.withLock { $0.append(phase) } },
            localReadPublicationIO: io, localReadPublicationTimeout: .seconds(1),
            localReadKeyPersistOperation: { _, _, _ in
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 15), .success)
                effects.withLock { $0 += 1 }
                return true
            })
        let unlock = Task { await vm.unlock(password: fixturePassword); returned.fulfill() }
        await fulfillment(of: [entered], timeout: 30)
        await fulfillment(of: [returned], timeout: 7)
        XCTAssertEqual(phases.withLock { $0 }, ["read-key-unconfirmed"])
        vm.lock()
        XCTAssertNil(vm.compositeKey)
        XCTAssertNil(vm.sessionKey)
        release.signal()
        await fulfillment(of: [joined], timeout: 7)
        await unlock.value
        XCTAssertEqual(effects.withLock { $0 }, 1, "Claimed IO may complete; cancellation did not prove no effect")
        XCTAssertEqual(vm.state, .locked)
        XCTAssertNil(vm.rootGroup)
        XCTAssertNil(vm.compositeKey)
        XCTAssertNil(DatabaseListStore.databases.first { $0.id == reference.id }?.lastOpenedAt,
            "An abandoned publication must not write the list")
    }

    func testFailedLocalReadKeyPublicationStillRecordsTheOpenTime() async throws {
        struct PublicationRefused: Error {}
        let reference = try makeReference()
        let phases = OSAllocatedUnfairLock(initialState: [String]())
        let effects = OSAllocatedUnfairLock(initialState: 0)
        var io = DatabaseListStore.KeyCommitPublicationIO()
        io.beforeEffect = { throw PublicationRefused() }
        let vm = DatabaseViewModel(databaseReference: reference,
            localPublicationFailure: { phase, _ in phases.withLock { $0.append(phase) } },
            localReadPublicationIO: io,
            localReadKeyPersistOperation: { _, _, _ in effects.withLock { $0 += 1 }; return true })
        defer { vm.lock() }

        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertEqual(phases.withLock { $0 }, ["read-key"])
        XCTAssertEqual(effects.withLock { $0 }, 0)
        let stored = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        XCTAssertNotNil(stored.lastOpenedAt)
        XCTAssertEqual(vm.databaseReference.lastOpenedAt, stored.lastOpenedAt)
    }

    func testUnregisteredReferenceCanReadButCannotPublishKeysOrResurrectItsRegistryEntry() async throws {
        let reference = try TestDatabaseSupport.makeReference(for: fixtureURL())
        let publications = OSAllocatedUnfairLock(initialState: 0)
        let vm = DatabaseViewModel(databaseReference: reference, localReadKeyPersistOperation: { _, _, _ in
            publications.withLock { $0 += 1 }
            return true
        })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertEqual(publications.withLock { $0 }, 0)
        XCTAssertFalse(DatabaseListStore.databases.contains { $0.id == reference.id })
    }

    func testRecoveryExportCanonicalTimestampProofStillRejectsDroppedEditAttachmentAndXML() async throws {
        let fixture = try Data(contentsOf: fixtureURL())
        try await Task.detached {
            let session = SymmetricKey(size: .bits256)
            let key = try KDBXCrypto.compositeKey(password: "recovery proof")
            let root = KPGroup(name: "Recovery proof")
            root.unknownXML = OpaqueXMLNodes(nodes: [.init(insertionIndex: 0, xml: "<ProofExtension>keep</ProofExtension>")])
            let edited = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: session, binaryPoolFields: []).apply(
                .createEntry(parentGroupID: root.id, draft: EntryDraftPayload(title: "Keep edit", password: "protected",
                    attachments: [.new(name: "proof.bin", data: Data("attachment bytes".utf8))])))
            let expectedRoot = edited.rootGroup
            expectedRoot.entries[0].creationTime = Date(timeIntervalSince1970: 1_700_000_000.625)
            let expected = DatabaseDraft(rootGroup: expectedRoot, meta: edited.meta, sessionKey: session, binaryPoolFields: edited.binaryPoolFields)
            var header = try KDBXContainer.readHeader(from: fixture)
            header.kdfParameters = try DatabaseCreationDefaults.aesKDFParameters(rounds: 1)
            let bytes = try expected.write(compositeKey: key, header: header, kdfPolicy: .mainApp)
            let reopened = try KDBXParser.parseWithMetaAndHeader(data: bytes, compositeKey: key, sessionKey: session)
            XCTAssertNotEqual(try KDBXWriter.document(rootGroup: expectedRoot, meta: edited.meta, sessionKey: session),
                try KDBXWriter.document(rootGroup: reopened.rootGroup, meta: reopened.meta, sessionKey: session))
            try DatabaseViewModel.verifyRecoveryExport(bytes, draft: expected, compositeKey: key)
            for loss in ["edit", "attachment", "xml"] {
                let changed = expectedRoot.deepCopy()
                var pool = edited.binaryPoolFields
                if loss == "edit" { changed.entries[0].title = "Missing edit" }
                if loss == "attachment" { changed.entries[0].attachments = []; pool = [] }
                if loss == "xml" { changed.unknownXML = .empty }
                let omitted = DatabaseDraft(rootGroup: changed, meta: edited.meta, sessionKey: session, binaryPoolFields: pool)
                let incomplete = try omitted.write(compositeKey: key, header: header, kdfPolicy: .mainApp)
                XCTAssertThrowsError(try DatabaseViewModel.verifyRecoveryExport(incomplete, draft: expected, compositeKey: key), loss)
            }
        }.value
    }

    func testCreatedAppOnlyDraftExportsFromItsAuthenticatedCreationCiphertextWithoutDiskOrBackup() async throws {
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        var verifiedCases = Set<Bool>()
        for attemptsFirstSave in [false, true] {
            let created: CreatedDatabase
            do {
                created = try await DatabaseCreationService.create(request: DatabaseCreationRequest(
                displayName: attemptsFirstSave ? "Creation Recovery After Failed Save" : "Creation Recovery Before Save",
                    destination: .appOnlyAcknowledged, password: "created key"))
            } catch {
                let diagnostic = trace.failure(error, at: "create attemptsFirstSave=\(attemptsFirstSave)")
                XCTFail(diagnostic)
                throw error
            }
            let cache = DatabaseListStore.cacheLocation(for: created.reference)
            let initialBytes: Data
            do { initialBytes = try Data(contentsOf: cache) }
            catch {
                let diagnostic = trace.failure(error, at: "read-created-cache attemptsFirstSave=\(attemptsFirstSave)")
                XCTFail(diagnostic)
                throw error
            }
            XCTAssertEqual(created.encryptedSnapshot, initialBytes)
            let live = LocalDatabaseSaver.Environment.live
            let vm = DatabaseViewModel(createdDatabase: created, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
                var environment = live
                environment.localPublicationFailure = { trace.record($0, $1) }
                // A real file where the backup directory belongs fails before any backup exists.
                environment.backupDirectoryURL = { _ in cache }
                return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                    openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                    newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
            })
            defer { vm.lock() }
            var stage = "draft-edit"
            do {
                let root = try XCTUnwrap(vm.visibleRootGroupID)
                try vm.applyEntryEdit(.createEntry(parentGroupID: root, draft: EntryDraftPayload(title: "Not Yet Saved", password: "draft secret",
                    attachments: [.new(name: "creation.bin", data: Data("creation binary".utf8))])))
                if attemptsFirstSave {
                    do { try await vm.save(); XCTFail("The real backup-directory collision must fail") }
                    catch { XCTAssertTrue(error is LocalSaveBeforeReplacementFailure) }
                }
                XCTAssertTrue(DatabaseListStore.recentBackups(for: created.reference).isEmpty)
                let draft = try XCTUnwrap(vm.draft)
                stage = "export-snapshot"
                let expected = try recoveryExportSnapshot(of: draft)
                stage = "remove-primary"
                try FileManager.default.removeItem(at: cache)
                XCTAssertTrue(vm.canExportLocalRecoveryDraft)
                #if os(iOS)
                XCTAssertTrue(DatabaseDetailsView(reference: created.reference, sessionViewModel: vm).showsLocalDraftExport)
                #else
                XCTAssertTrue(MacDatabaseSettingsModel(reference: created.reference, session: vm).showsLocalDraftExport)
                #endif
                stage = "export-draft"
                let copy = try await vm.makeLocalRecoveryExport()
                stage = "reparse-export"
                let parsed = try KDBXParser.parse(data: copy.data, compositeKey: created.compositeKey,
                    sessionKey: draft.writerSessionKey, kdfPolicy: .mainApp)
                let actual = try CompatibilitySnapshot(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: draft.writerSessionKey,
                    binaryPool: BinaryPool(rawFields: parsed.header.innerHeaderBinaryFields))
                stage = "compare-export"
                try KDBXCompatibilitySupport.assertWholeTreeUnchanged(before: expected, after: actual)
                XCTAssertEqual(actual.binaryPoolDigest, expected.binaryPoolDigest)
                XCTAssertEqual(vm.draft?.pendingEdits, draft.pendingEdits)
                XCTAssertTrue(vm.isDirty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
                vm.lock()
                XCTAssertFalse(vm.canExportLocalRecoveryDraft)
                verifiedCases.insert(attemptsFirstSave)
            } catch {
                let diagnostic = trace.failure(error, at: stage + " attemptsFirstSave=\(attemptsFirstSave)")
                XCTFail(diagnostic)
                throw error
            }

        }
        XCTAssertEqual(verifiedCases, Set([false, true]))

    }

    func testKeeForgeOnlyUnconfirmedRekeyRetiresAfterExplicitDurableSameEpochSave() async throws {
        let created = try await DatabaseCreationService.create(request: DatabaseCreationRequest(
            displayName: "App Only Retirement", destination: .appOnlyAcknowledged, password: "original app-only key"))
        let denySync = OSAllocatedUnfairLock(initialState: true)
        let crypto = OSAllocatedUnfairLock(initialState: 0)
        let live = LocalDatabaseSaver.Environment.live
        let vm = DatabaseViewModel(createdDatabase: created, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            var environment = live
            environment.encryptDraft = { draft, key, header, policy in
                crypto.withLock { $0 += 1 }; return try live.encryptDraft(draft, key, header, policy)
            }
            environment.replaceFileAtomically = { bytes, target, baseline, authorization in
                var io = LocalDatabaseSaver.ReplacementIO()
                io.synchronize = { directory in
                    if denySync.withLock({ $0 }) { throw POSIXError(.EIO) }
                    try synchronizeDirectory(directory)
                }
                return try LocalDatabaseSaver.replaceFileAtomically(bytes, at: target, expectedSHA512: baseline, authorization: authorization, io: io)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        })
        defer { vm.lock() }
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNil(vm.databaseReference.bookmarkData)
        do { try await vm.changeMasterKey(newPassword: "settled app-only key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil); XCTFail("Expected unconfirmed target") }
        catch { XCTAssertTrue(error is SaveDurabilityWarning) }
        XCTAssertTrue(try PendingLocalSaveStore.recovery(for: created.reference.id).keyEvidence?.targetDurabilityUnconfirmed == true)
        denySync.withLock { $0 = false }
        try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
            draft: EntryDraftPayload(title: "After App-Only Rekey", password: "kept")))
        try await vm.save()
        let settled = try PendingLocalSaveStore.recovery(for: created.reference.id)
        XCTAssertNil(settled.keyEvidence)
        XCTAssertNil(settled.admission)
        XCTAssertFalse(settled.needsRecovery)
        XCTAssertEqual(crypto.withLock { $0 }, 2)
        let bytes = try Data(contentsOf: DatabaseListStore.cacheLocation(for: created.reference))
        let parsed = try KDBXParser.parse(data: bytes, password: "settled app-only key", sessionKey: SymmetricKey(size: .bits256))
        XCTAssertTrue(parsed.allEntries.contains { $0.title == "After App-Only Rekey" })
    }

    func testOrdinaryWarningWithGrownDraftExportsWithoutWitnessDiskOrReadableOwner() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ordinary-draft-recovery.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let gate = InFlightSaveGate()
        let counts = OSAllocatedUnfairLock(initialState: (crypto: 0, replaces: 0))
        let live = LocalDatabaseSaver.Environment.live
        let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            await gate.parkFirstCall()
            var environment = live
            environment.encryptDraft = { draft, key, header, policy in
                counts.withLock { $0.crypto += 1 }; return try live.encryptDraft(draft, key, header, policy)
            }
            environment.replaceFileAtomically = { data, target, baseline, authorization in
                counts.withLock { $0.replaces += 1 }
                var io = LocalDatabaseSaver.ReplacementIO()
                io.synchronize = { _ in throw POSIXError(.EIO) }
                return try LocalDatabaseSaver.replaceFileAtomically(data, at: target, expectedSHA512: baseline,
                    authorization: authorization, io: io)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        let root = TestDatabaseSupport.visibleRootGroupID(in: try XCTUnwrap(vm.rootGroup))
        try vm.applyEntryEdit(.createEntry(parentGroupID: root, draft: EntryDraftPayload(title: "Written Before Warning", password: "first")))
        let save = Task { try await vm.save() }
        do {
            try await gate.firstCallStarted(for: save)
            try vm.applyEntryEdit(.createEntry(parentGroupID: root, draft: EntryDraftPayload(title: "Only In Grown Draft", password: "second",
                attachments: [.new(name: "draft.bin", data: Data("retained binary".utf8))])))
            await gate.releaseFirstCall()
            do { try await save.value; XCTFail("Expected final file sync warning") } catch { XCTAssertTrue(error is SaveDurabilityWarning) }
            XCTAssertNil(try PendingLocalSaveStore.recovery(for: reference.id).keyEvidence)
            XCTAssertEqual(counts.withLock { $0.crypto }, 1)
            XCTAssertEqual(counts.withLock { $0.replaces }, 1)
            let draft = try XCTUnwrap(vm.draft)
            let expected = try recoveryExportSnapshot(of: draft)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: reference))
            try FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: reference))
            let owner = AppGroupContainer.url.appendingPathComponent("pending-local-save-owners/\(reference.id.uuidString)/owner.json")
            try writeAtomicallyAndDurably(Data("{unreadable owner".utf8), to: owner)
            XCTAssertTrue(try PendingLocalSaveStore.recovery(for: reference.id).ownerUnavailable)
            XCTAssertTrue(vm.canExportLocalRecoveryDraft)
            #if os(iOS)
            XCTAssertTrue(DatabaseDetailsView(reference: reference, sessionViewModel: vm).showsLocalDraftExport)
            #else
            XCTAssertTrue(MacDatabaseSettingsModel(reference: reference, session: vm).showsLocalDraftExport)
            #endif
            let exported = try await vm.makeLocalRecoveryExport()
            let parsed = try KDBXParser.parse(data: exported.data, compositeKey: XCTUnwrap(vm.compositeKey),
                sessionKey: draft.writerSessionKey, kdfPolicy: .mainApp)
            let actual = try CompatibilitySnapshot(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: draft.writerSessionKey,
                binaryPool: BinaryPool(rawFields: parsed.header.innerHeaderBinaryFields))
            try KDBXCompatibilitySupport.assertWholeTreeUnchanged(before: expected, after: actual)
            XCTAssertEqual(expected.binaryPoolDigest, actual.binaryPoolDigest)
            XCTAssertEqual(vm.draft?.pendingEdits, draft.pendingEdits)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            vm.lock()
            XCTAssertFalse(vm.canExportLocalRecoveryDraft)
            #if os(iOS)
            XCTAssertFalse(DatabaseDetailsView(reference: reference, sessionViewModel: vm).showsLocalDraftExport)
            #else
            XCTAssertFalse(MacDatabaseSettingsModel(reference: reference, session: vm).showsLocalDraftExport)
            #endif
        } catch {
            await gate.releaseFirstCall()
            _ = await save.result
            throw error
        }
    }

    func testRestartUnconfirmedKeyPublicationKeepsProvenNewKeyCopyWithoutAuthorizingOldTargetWrites() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("rollback-recovery.kdbx")
        let oldBytes = try Data(contentsOf: fixtureURL())
        try oldBytes.write(to: url)
        var reference = try DatabaseListStore.add(url: url)
        reference.isDocumentsResident = true
        DatabaseListStore.testUpsert(reference)
        DatabaseListStore.documentsDirectoryOverride = folder
        defer { DatabaseListStore.documentsDirectoryOverride = nil }
        let encryptions = OSAllocatedUnfairLock(initialState: 0)
        let live = LocalDatabaseSaver.Environment.live
        let operation: DatabaseViewModel.LocalSaveOperation = { draft, ref, key, hash, reconciled, newKey, settings in
            var environment = live
            environment.encryptDraft = { draft, key, header, policy in
                encryptions.withLock { $0 += 1 }; return try live.encryptDraft(draft, key, header, policy)
            }
            environment.replaceFileAtomically = { data, target, baseline, authorization in
                var io = LocalDatabaseSaver.ReplacementIO()
                io.synchronize = { _ in throw POSIXError(.EACCES) }
                return try LocalDatabaseSaver.replaceFileAtomically(data, at: target, expectedSHA512: baseline, authorization: authorization, io: io)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        }
        let first = try makeViewModel(reference: reference, localSaveOperation: operation)
        await first.unlock(password: fixturePassword)
        do { try await first.changeMasterKey(newPassword: "proven new key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil); XCTFail("Expected unconfirmed file durability") }
        catch { XCTAssertTrue(error is SaveDurabilityWarning) }
        let installed = try Data(contentsOf: url)
        let updated = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        first.lock()
        try oldBytes.write(to: url, options: .atomic)
        DocumentsVaultScanner.scan(directory: folder)
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: updated)), installed,
            "Finder replacement and scan cannot overwrite the only proven new-key ciphertext during active uncertainty")
        let snapshot = try PendingLocalSaveStore.recovery(for: reference.id)
        let witness = try XCTUnwrap(snapshot.keyEvidence)
        let exportedWhileLocked = try await LocalDatabaseSaver.exportKeyEpochCopy(witness, for: updated)
        XCTAssertEqual(exportedWhileLocked, installed)
        _ = try KDBXParser.parse(data: exportedWhileLocked, password: "proven new key", sessionKey: SymmetricKey(size: .bits256))
        let details = PendingLocalRecoveryViewModel(databaseID: reference.id, reference: updated)
        await details.refresh()
        XCTAssertTrue(details.targetNeedsRecovery)
        let oldKeyStores = OSAllocatedUnfairLock(initialState: 0)
        let restarted = DatabaseViewModel(databaseReference: updated, localSaveOperation: operation,
            localReadKeyPersistOperation: { _, _, _ in oldKeyStores.withLock { $0 += 1 }; return true })
        await restarted.unlock(password: fixturePassword)
        XCTAssertEqual(restarted.state, .unlocked, "A valid older file remains readable")
        XCTAssertEqual(oldKeyStores.withLock { $0 }, 0, "An older read cannot replace the saved new quick-unlock key")
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: updated)), installed)
        try restarted.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(restarted.rootGroup)),
            draft: EntryDraftPayload(title: "Readonly Recovery Draft", password: "preserve")))
        do { try await restarted.save(); XCTFail("An older file is not the settled new-key target") }
        catch let failure as LocalSaveBeforeReplacementFailure {
            XCTAssertEqual(failure.underlying as? PendingLocalSaveStore.OwnershipError, .targetChanged)
        }
        XCTAssertEqual(encryptions.withLock { $0 }, 1)
        XCTAssertEqual(try Data(contentsOf: url), oldBytes)
        let draftCopy = try await restarted.makeLocalRecoveryExport()
        let reopened = try KDBXParser.parse(data: draftCopy.data, password: fixturePassword, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertTrue(reopened.allEntries.contains { $0.title == "Readonly Recovery Draft" })
        XCTAssertTrue(restarted.isDirty)
        restarted.lock()
        let foreign = Data("foreign ciphertext".utf8)
        try foreign.write(to: DatabaseListStore.cacheLocation(for: updated), options: .atomic)
        do { _ = try await LocalDatabaseSaver.exportKeyEpochCopy(witness, for: updated); XCTFail("A changed cache cannot be exported as the saved key snapshot") }
        catch { XCTAssertEqual(error as? PendingLocalSaveStore.OwnershipError, .sourceChanged) }
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: updated)), foreign)
        try FileManager.default.removeItem(at: url)
        let missingNeedsRecovery = await LocalDatabaseSaver.keyTargetNeedsRecovery(for: updated, snapshot: snapshot)
        XCTAssertTrue(missingNeedsRecovery)
        XCTAssertEqual(encryptions.withLock { $0 }, 1)
    }

    private struct LocalInteropSetup {
        let vm: DatabaseViewModel
        let url: URL
        let original: Data
        let prior: Data
        let effects: OSAllocatedUnfairLock<(crypto: Int, replace: Int, exports: Int)>
    }

    private func recoveryExportSnapshot(of draft: DatabaseDraft) throws -> CompatibilitySnapshot {
        let document = try KDBXWriter.document(rootGroup: draft.rootGroup, meta: draft.meta, sessionKey: draft.writerSessionKey)
        let key = Data(repeating: 0x59, count: 64)
        let xml = try document.serialized(innerStream: .chaCha20, innerStreamKey: key)
        let encoded = try KDBXDocument.read(xml: xml, innerStreamID: 3, innerStreamKey: key)
        let model = KDBXParser.model(from: encoded, sessionKey: draft.writerSessionKey)
        return try CompatibilitySnapshot(rootGroup: model.rootGroup, meta: model.meta, sessionKey: draft.writerSessionKey,
            binaryPool: BinaryPool(rawFields: draft.binaryPoolFields ?? []))
    }

    private func makeLocalInteropSetup(unconfirmed: Bool = false,
        trace: TestDatabaseSupport.LocalPublicationTrace = .init()
    ) async throws -> LocalInteropSetup {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("external-interop.kdbx")
        let original = try Data(contentsOf: fixtureURL())
        try original.write(to: url)
        let keyURL = folder.appendingPathComponent("interop.keyx")
        let keyData = Data(repeating: 0x4A, count: 32)
        try keyData.write(to: keyURL)
        let reference = try DatabaseListStore.add(url: url)
        let effects = OSAllocatedUnfairLock(initialState: (crypto: 0, replace: 0, exports: 0))
        let live = LocalDatabaseSaver.Environment.live
        let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            var environment = live
            environment.localPublicationFailure = { trace.record($0, $1) }
            environment.encryptDraft = { draft, key, header, policy in
                effects.withLock { $0.crypto += 1 }
                return try live.encryptDraft(draft, key, header, policy)
            }
            environment.replaceFileAtomically = { bytes, target, baseline, authorization in
                effects.withLock { $0.replace += 1 }
                var io = LocalDatabaseSaver.ReplacementIO()
                io.observedFailure = { stage, error in
                    trace.record("interop-replacement-" + stage, error)
                    TestDatabaseSupport.reportLocalPublicationFailure("interop-replacement-" + stage, error, reference: ref)
                }
                if unconfirmed { io.synchronize = { _ in throw POSIXError(.EACCES) } }
                return try LocalDatabaseSaver.replaceFileAtomically(bytes, at: target,
                    expectedSHA512: baseline, authorization: authorization, io: io)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        }, localPublicationFailure: { trace.record($0, $1) }, conflictCopyEncryptionOperation: { draft, key, bytes in
            effects.withLock { $0.exports += 1 }
            return try await DatabaseViewModel.encryptConflictCopy(draft: draft, compositeKey: key, sourceData: bytes)
        })
        await vm.unlock(password: fixturePassword)
        do {
            try await vm.changeMasterKey(newPassword: "interop epoch key", newKeyFileData: keyData,
                newKeyFileBookmarkData: SecurityScopedBookmarkManager.makeBookmarkData(for: keyURL, readOnly: true),
                newKeyFileFilename: keyURL.lastPathComponent)
            if unconfirmed { XCTFail("Expected target warning") }
        } catch {
            if unconfirmed { XCTAssertTrue(error is SaveDurabilityWarning, trace.failure(error, at: "interop-rekey")) }
            else {
                XCTFail(trace.failure(error, at: "interop-rekey"))
                vm.lock()
                throw error
            }
        }
        return LocalInteropSetup(vm: vm, url: url, original: original, prior: try Data(contentsOf: url), effects: effects)
    }

    @discardableResult
    func testDraftRecoveryExportRejectsMissingEditsAndEncoderFailureWithoutClearingDraft() async throws {
        for fault in ["missing-edits", "encoder-error"] {
            let setup = try await makeLocalInteropSetup()
            setup.vm.lock()
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let vm = try makeViewModel(reference: setup.vm.databaseReference, conflictCopyEncryptionOperation: { _, _, bytes in
                calls.withLock { $0 += 1 }
                if fault == "encoder-error" { throw POSIXError(.EIO) }
                return bytes
            })
            defer { vm.lock() }
            await vm.unlock(password: "interop epoch key", keyFileData: Data(repeating: 0x4A, count: 32))
            try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
                draft: EntryDraftPayload(title: "Never Omit This Draft", password: "keep")))
            let log = try XCTUnwrap(vm.draft).pendingEdits
            let owner = try PendingLocalSaveStore.recovery(for: vm.databaseReference.id)
            try FileManager.default.removeItem(at: setup.url)
            try? FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: vm.databaseReference))
            try? FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: vm.databaseReference))
            do { _ = try await vm.makeLocalRecoveryExport(); XCTFail("No unverified output may reach the exporter") } catch {}
            XCTAssertTrue(vm.isDirty)
            XCTAssertEqual(vm.draft?.pendingEdits, log)
            XCTAssertEqual(calls.withLock { $0 }, 1)
            XCTAssertEqual(try PendingLocalSaveStore.recovery(for: vm.databaseReference.id).ownerObservation, owner.ownerObservation)
            XCTAssertFalse(FileManager.default.fileExists(atPath: setup.url.path))
            XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Never Omit This Draft" } == true)
            XCTAssertNotNil(vm.authenticatedLocalCiphertext)
        }
    }

    func testDraftExportRejectsEditsAndLockArrivingDuringEncryptionWithoutLatePresentation() async throws {
        for event in ["edit", "lock"] {
            let setup = try await makeLocalInteropSetup()
            setup.vm.lock()
            let gate = InFlightSaveGate()
            let vm = try makeViewModel(reference: setup.vm.databaseReference, conflictCopyEncryptionOperation: { draft, key, bytes in
                await gate.parkFirstCall()
                return try await DatabaseViewModel.encryptConflictCopy(draft: draft, compositeKey: key, sourceData: bytes)
            })
            defer { vm.lock() }
            await vm.unlock(password: "interop epoch key", keyFileData: Data(repeating: 0x4A, count: 32))
            try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
                draft: EntryDraftPayload(title: "Captured Export Draft", password: "keep")))
            let operation = Task { try await vm.makeLocalRecoveryExport() }
            do {
                try await gate.firstCallStarted(for: operation)
                if event == "edit" {
                    try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
                        draft: EntryDraftPayload(title: "Later Export Draft", password: "preserve")))
                } else { vm.lock() }
                await gate.releaseFirstCall()
                do { _ = try await operation.value; XCTFail("An obsolete export cannot reach presentation") } catch {}
                if event == "edit" {
                    XCTAssertTrue(vm.isDirty)
                    XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Later Export Draft" } == true)
                } else {
                    XCTAssertEqual(vm.state, .locked)
                    XCTAssertNil(vm.authenticatedLocalCiphertext)
                    XCTAssertNil(vm.draft)
                }
                XCTAssertEqual(try Data(contentsOf: setup.url), setup.prior)
            } catch {
                await gate.releaseFirstCall()
                _ = await operation.result
                throw error
            }
        }
    }

    func testCoordinatorFailureAfterRealRekeyPersistsUnconfirmedTargetAcrossDetailsAndRestart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("coordinator-warning.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let counts = OSAllocatedUnfairLock(initialState: (crypto: 0, replace: 0))
        let live = LocalDatabaseSaver.Environment.live
        let vm = try makeViewModel(reference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            var environment = live
            environment.encryptDraft = { draft, key, header, policy in
                counts.withLock { $0.crypto += 1 }; return try live.encryptDraft(draft, key, header, policy)
            }
            environment.replaceFileAtomically = { data, target, baseline, authorization in
                counts.withLock { $0.replace += 1 }
                var io = LocalDatabaseSaver.ReplacementIO()
                io.coordinationCompletion = { throw POSIXError(.EIO) }
                return try LocalDatabaseSaver.replaceFileAtomically(data, at: target,
                    expectedSHA512: baseline, authorization: authorization, io: io)
            }
            return try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
        })
        await vm.unlock(password: fixturePassword)
        do { try await vm.changeMasterKey(newPassword: "coordination new key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil); XCTFail("Expected a target warning") }
        catch { XCTAssertTrue(error is SaveDurabilityWarning) }
        let snapshot = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertTrue(try XCTUnwrap(snapshot.keyEvidence).targetDurabilityUnconfirmed)
        XCTAssertNil(snapshot.admission)
        let details = PendingLocalRecoveryViewModel(databaseID: reference.id, reference: vm.databaseReference)
        await details.refresh()
        XCTAssertTrue(try XCTUnwrap(details.snapshot?.keyEvidence).targetDurabilityUnconfirmed)
        vm.lock()
        XCTAssertNil(vm.authenticatedLocalCiphertext)
        let restarted = try makeViewModel(reference: try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id }))
        await restarted.unlock(password: "coordination new key")
        XCTAssertEqual(restarted.state, .unlocked)
        XCTAssertTrue(try XCTUnwrap(PendingLocalSaveStore.recovery(for: reference.id).keyEvidence).targetDurabilityUnconfirmed)
        XCTAssertEqual(counts.withLock { $0.crypto }, 1)
        XCTAssertEqual(counts.withLock { $0.replace }, 1)
        restarted.lock()
    }

    func testPlannedSameEpochWriteRecoveryCannotInheritPreviousConfirmedDurability() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("planned-recovery.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let originalBytes = try Data(contentsOf: fixtureURL())
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let ownerWrites = OSAllocatedUnfairLock(initialState: 0)
        let replacementObserved = OSAllocatedUnfairLock(initialState: false)
        let live = LocalDatabaseSaver.Environment.live
        let operation: DatabaseViewModel.LocalSaveOperation = { draft, ref, key, hash, reconciled, newKey, settings in
            let call = calls.withLock { value in value += 1; return value }
            var environment = live
            if call == 2 {
                environment.replaceFileAtomically = { data, target, baseline, authorization in
                    var io = LocalDatabaseSaver.ReplacementIO()
                    io.synchronize = { _ in
                        replacementObserved.withLock { $0 = true }
                        throw POSIXError(.EIO)
                    }
                    return try LocalDatabaseSaver.replaceFileAtomically(data, at: target,
                        expectedSHA512: baseline, authorization: authorization, io: io)
                }
                environment.pendingLocalStorageIO.fileIO = { destination in
                    var writer = DurableFileWriteIO()
                    if destination.lastPathComponent == "owner.json", replacementObserved.withLock({ $0 }) {
                        let number = ownerWrites.withLock { value in value += 1; return value }
                        if number == 1 { writer.write = { _, _, _ in 0 } }
                    }
                    return writer
                }
            }
            let outcome = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
            if call == 1 {
                // An old-epoch arrival keeps publication unresolved instead of creating a permanent idle pin.
                XCTAssertThrowsError(try PendingLocalSaveStore.prepareSource(originalBytes,
                    for: ref.id, masterKeyChangedAt: ref.lastMasterKeyChangeAt, baseCacheSHA512: hash))
            }
            return outcome
        }
        let vm = try makeViewModel(reference: reference, localSaveOperation: operation)
        await vm.unlock(password: fixturePassword)
        try await vm.changeMasterKey(newPassword: "same epoch key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        let oldSource = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertTrue(try XCTUnwrap(oldSource.keyEvidence).targetState.isConfirmed)
        XCTAssertEqual(try PendingLocalSaveStore.discard(oldSource), .resolved)
        let installed = try Data(contentsOf: url)
        let source = try PendingLocalSaveStore.prepareSource(installed, for: reference.id,
            masterKeyChangedAt: vm.databaseReference.lastMasterKeyChangeAt, baseCacheSHA512: FileDigest.sha512(installed))
        XCTAssertEqual(PendingLocalSaveStore.activateSource(source), .accepted)
        try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
            draft: EntryDraftPayload(title: "Unconfirmed Planned Output", password: "preserve")))
        do { try await vm.save(); XCTFail("Expected target warning") }
        catch { XCTAssertTrue(error is SaveDurabilityWarning) }
        let interrupted = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertNotNil(interrupted.keyEvidence?.pending)
        XCTAssertEqual(try LocalDatabaseSaver.confirmInstalledKeyChange(for: vm.databaseReference, snapshot: interrupted), .resolved)
        let confirmedMetadata = try XCTUnwrap(PendingLocalSaveStore.recovery(for: reference.id).keyEvidence)
        XCTAssertNil(confirmedMetadata.pending)
        XCTAssertTrue(confirmedMetadata.targetDurabilityUnconfirmed)
        XCTAssertEqual(confirmedMetadata.sha512, FileDigest.sha512(try Data(contentsOf: url)))
        vm.lock()
        let restarted = try makeViewModel(reference: try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id }), localSaveOperation: operation)
        await restarted.unlock(password: "same epoch key")
        XCTAssertTrue(try XCTUnwrap(PendingLocalSaveStore.recovery(for: reference.id).keyEvidence).targetDurabilityUnconfirmed)
        try restarted.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(restarted.rootGroup)),
            draft: EntryDraftPayload(title: "Explicit Durable Followup", password: "next")))
        // Keep the eligible source owned; this checks the writer before a separate automatic merge.
        let followup = try await operation(XCTUnwrap(restarted.draft), restarted.databaseReference,
            XCTUnwrap(restarted.compositeKey), XCTUnwrap(restarted.openTimeSHA512), nil, nil, nil)
        guard case .saved = followup else { return XCTFail("Explicit followup must be durably saved") }
        XCTAssertTrue(try XCTUnwrap(PendingLocalSaveStore.recovery(for: reference.id).keyEvidence).targetState.isConfirmed)
        XCTAssertEqual(try PendingLocalSaveStore.export(source.receipt, for: reference.id), installed)
        XCTAssertEqual(calls.withLock { $0 }, 3)
        restarted.lock()
    }

    func testRekeyRAMCiphertextExportsFullDraftAfterAllHeaderCopiesDisappearAndClearsOnLock() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ram-recovery.kdbx")
        try Data(contentsOf: fixtureURL()).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        let vm = try makeViewModel(reference: reference)
        await vm.unlock(password: fixturePassword)
        try await vm.changeMasterKey(newPassword: "RAM context new key", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
            draft: EntryDraftPayload(title: "Only In This Session", password: "unsaved secret")))
        let draft = try XCTUnwrap(vm.draft)
        let before = try recoveryExportSnapshot(of: draft)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: reference))
        try FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: reference))
        let payload = try await vm.makeLocalRecoveryExport()
        let opened = try KDBXParser.parse(data: payload.data, compositeKey: XCTUnwrap(vm.compositeKey),
            sessionKey: draft.writerSessionKey, kdfPolicy: .mainApp)
        let after = try CompatibilitySnapshot(rootGroup: opened.rootGroup, meta: opened.meta, sessionKey: draft.writerSessionKey,
            binaryPool: BinaryPool(rawFields: opened.header.innerHeaderBinaryFields))
        try KDBXCompatibilitySupport.assertWholeTreeUnchanged(before: before, after: after)
        XCTAssertEqual(after.binaryPoolDigest, before.binaryPoolDigest)
        XCTAssertTrue(vm.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNotNil(vm.authenticatedLocalCiphertext)
        vm.lock()
        XCTAssertNil(vm.authenticatedLocalCiphertext)
        do { _ = try await vm.makeLocalRecoveryExport(); XCTFail("Locked session cannot export a draft") }
        catch { XCTAssertTrue(error is SaveError) }
    }

    // MARK: - Change master key (#59)

    func testChangeMasterKeyToNewPasswordUpdatesSessionKeyAndHash() async throws {
        let capturedKeys = RekeyedKeyCapture()
        let vm = try makeViewModel(
            localSaveOperation: { draft, reference, compositeKey, hash, reconciled, newCompositeKey, settings in
                capturedKeys.record(oldKey: compositeKey, newKey: newCompositeKey)
                return try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: compositeKey,
                    openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                    newCompositeKey: newCompositeKey, encryptionSettings: settings)
            }
        )

        await vm.unlock(password: fixturePassword)
        let oldCompositeKey = try XCTUnwrap(vm.compositeKey)
        XCTAssertEqual(vm.masterKeyComposition, .init(hasPassword: true, hasKeyFile: false))

        if !vm.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(vm.databaseReference) }

        try await vm.changeMasterKey(
            newPassword: "rotated-master",
            newKeyFileData: nil,
            newKeyFileBookmarkData: nil,
            newKeyFileFilename: nil
        )

        let expectedNewKey = try KDBXCrypto.compositeKey(password: "rotated-master", keyFileData: nil)
        XCTAssertEqual(capturedKeys.oldKey, oldCompositeKey)
        XCTAssertEqual(capturedKeys.newKey, expectedNewKey)
        XCTAssertEqual(vm.masterKeyComposition, .init(hasPassword: true, hasKeyFile: false))
        XCTAssertEqual(vm.compositeKey, expectedNewKey)
        XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(try Data(contentsOf: fixtureURL())))
        XCTAssertNil(vm.draft)
        XCTAssertFalse(vm.isSaving)
        XCTAssertState(vm.state, is: .unlocked)
    }

    func testChangeMasterKeyAddingKeyFilePersistsAssociationOnReference() async throws {
        let keyFileData = Data("rekey key file bytes".utf8)
        let bookmarkData = Data("rekey-bookmark".utf8)
        let reference = try makeReference()
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(
        )

        await vm.unlock(password: fixturePassword)

        if !vm.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(vm.databaseReference) }

        try await vm.changeMasterKey(
            newPassword: "rotated-master",
            newKeyFileData: keyFileData,
            newKeyFileBookmarkData: bookmarkData,
            newKeyFileFilename: "vault.key"
        )

        XCTAssertEqual(
            vm.compositeKey,
            try KDBXCrypto.compositeKey(password: "rotated-master", keyFileData: keyFileData)
        )
        XCTAssertEqual(vm.databaseReference.keyFileBookmarkData, bookmarkData)
        XCTAssertEqual(vm.databaseReference.keyFileFilename, "vault.key")
        XCTAssertEqual(vm.masterKeyComposition, .init(hasPassword: true, hasKeyFile: true))
        let stored = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == vm.databaseReference.id }))
        XCTAssertEqual(stored.keyFileBookmarkData, bookmarkData)
        XCTAssertEqual(stored.keyFileFilename, "vault.key")
    }

    func testRejectedRemovalDuringInstalledMasterKeyChangeAllowsCompletion() async throws {
        let url = try fixtureURL()
        let reference = try DatabaseListStore.add(url: url)
        let vm = try makeViewModel(reference: reference,
            localSaveOperation: { draft, reference, key, hash, reconciled, newKey, settings in
                let result = try await LocalDatabaseSaver.save(draft: draft, reference: reference,
                    compositeKey: key, openTimeSHA512: hash, reconciledRemoteSHA512: reconciled,
                    kdfPolicy: .mainApp, newCompositeKey: newKey, encryptionSettings: settings)
                let removed = await MainActor.run { DatabaseListStore.remove(id: reference.id) }
                XCTAssertFalse(removed, "An installed key change must retain its recovery before removal")
                return result
            })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        try await vm.changeMasterKey(newPassword: "rotated", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        XCTAssertTrue(DatabaseListStore.databases.contains { $0.id == reference.id })
        let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertFalse(recovery.isRevoked)
        XCTAssertNil(recovery.admission)
        let bytes = try Data(contentsOf: url)
        let newKey = KDBXCrypto.compositeKey(password: "rotated")
        XCTAssertEqual(vm.compositeKey, newKey)
        _ = try KDBXParser.parse(data: bytes, compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try KDBXParser.parse(data: bytes,
            compositeKey: KDBXCrypto.compositeKey(password: fixturePassword), sessionKey: SymmetricKey(size: .bits256)))
    }

    func testChangeMasterKeyRemovingKeyFileClearsAssociationOnReference() async throws {
        var reference = try makeReference()
        reference.keyFileBookmarkData = Data("stale-bookmark".utf8)
        reference.keyFileFilename = "old.key"
        DatabaseListStore.testUpsert(reference)
        let vm = try makeViewModel(
            reference: reference
        )

        await vm.unlock(password: fixturePassword)

        if !vm.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(vm.databaseReference) }

        try await vm.changeMasterKey(
            newPassword: "password-only",
            newKeyFileData: nil,
            newKeyFileBookmarkData: nil,
            newKeyFileFilename: nil
        )

        XCTAssertNil(vm.databaseReference.keyFileBookmarkData)
        XCTAssertNil(vm.databaseReference.keyFileFilename)
        let stored = try XCTUnwrap(DatabaseListStore.databases.first(where: { $0.id == reference.id }))
        XCTAssertNil(stored.keyFileBookmarkData)
        XCTAssertNil(stored.keyFileFilename)
    }

    func testChangeMasterKeyCloudRoutesNewKeyThroughCloudSaveOperation() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let fixtureData = try Data(contentsOf: fixtureURL())
        try DatabaseListStore.cacheDatabaseCopy(fixtureData, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let capturedKeys = RekeyedKeyCapture()
        let storedKeys = RekeyedKeyCapture()
        let transport = CloudJournalTransport(remote: fixtureData, revision: "rev-A",
            response: .init(modifiedDate: .now, contentHash: nil, size: 0, rev: "rev-B"))
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = { _ in try transport.metadata(byteCount: fixtureData.count) }
        environment.downloadRemoteData = { _ in transport.download(fallback: fixtureData) }
        environment.upload = { _, bytes, rev, _ in try await transport.upload(bytes, revision: rev) }
        environment.revisionIdentifiesContent = { _, _ in false }
        let saver = environment
        let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: cacheURL, data: fixtureData, status: .current)
        }, cloudSaveOperation: { draft, reference, key, sha, remoteSHA, rev, newKey, settings in
            capturedKeys.record(oldKey: key, newKey: newKey, expectedRev: rev)
            return try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: remoteSHA, expectedRev: rev,
                kdfPolicy: .mainApp, newCompositeKey: newKey, encryptionSettings: settings, environment: saver)
        }, storedKeyPresenceCheck: { _ in true },
           storedKeyStoreOperation: { key, _ in storedKeys.record(oldKey: nil, newKey: key) })
        await vm.unlock(password: fixturePassword)
        let oldKey = try XCTUnwrap(vm.compositeKey)
        try await vm.changeMasterKey(newPassword: "cloud-rotated", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        let newKey = try KDBXCrypto.compositeKey(password: "cloud-rotated", keyFileData: nil)
        let bytes = try Data(contentsOf: cacheURL)
        XCTAssertEqual(capturedKeys.oldKey, oldKey)
        XCTAssertEqual(capturedKeys.newKey, newKey)
        XCTAssertEqual(capturedKeys.expectedRev, "rev-A")
        XCTAssertEqual(storedKeys.newKey, newKey)
        XCTAssertEqual(vm.compositeKey, newKey)
        XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(bytes))
        XCTAssertEqual(transport.effects.uploads.count, 1)
        XCTAssertEqual(transport.effects.uploads.first?.bytes, bytes)
        _ = try KDBXParser.parseWithMetaAndHeader(data: bytes, compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try KDBXParser.parseWithMetaAndHeader(data: bytes, compositeKey: oldKey, sessionKey: SymmetricKey(size: .bits256)))
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        XCTAssertNotEqual(current.cloudSyncMetadata?.keyEpoch, reference.cloudSyncMetadata?.keyEpoch)
        XCTAssertNil(current.keyFileBookmarkData)
        XCTAssertNil(current.keyFileFilename)
        XCTAssertEqual(current.expectedCloudRevision, "rev-B")
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
    }

    func testCloudRekeyUnknownUploadRetainsPayloadWithoutResending() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let original = try Data(contentsOf: fixtureURL())
        try DatabaseListStore.cacheDatabaseCopy(original, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let storedKeys = RekeyedKeyCapture()
        let transport = CloudJournalTransport(remote: original, revision: "rev-A", uploadError: .networkUnavailable)
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = { _ in try transport.metadata(byteCount: original.count) }
        environment.downloadRemoteData = { _ in transport.download(fallback: original) }
        environment.upload = { _, bytes, rev, _ in try await transport.upload(bytes, revision: rev) }
        environment.revisionIdentifiesContent = { _, _ in false }
        let saver = environment
        let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: cacheURL, data: original, status: .current)
        }, cloudSaveOperation: { draft, reference, key, sha, remoteSHA, rev, newKey, settings in
            try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: remoteSHA, expectedRev: rev,
                kdfPolicy: .mainApp, newCompositeKey: newKey, encryptionSettings: settings, environment: saver)
        }, storedKeyPresenceCheck: { _ in true },
           storedKeyStoreOperation: { key, _ in storedKeys.record(oldKey: nil, newKey: key) })
        await vm.unlock(password: fixturePassword)
        let oldKey = try XCTUnwrap(vm.compositeKey)
        do {
            try await vm.changeMasterKey(newPassword: "cloud-rotated", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            XCTFail("Lost upload acknowledgement must remain uncertain")
        } catch { XCTAssertTrue(error is CloudSaveRecoveryWarning || error is CloudProviderError) }
        let marker = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertNotNil(marker.marker.uploadAttemptID)
        XCTAssertNil(marker.marker.confirmedAt)
        let payload = try PendingUploadQueue.readImmutablePayload(marker)
        let newKey = try KDBXCrypto.compositeKey(password: "cloud-rotated", keyFileData: nil)
        _ = try KDBXParser.parseWithMetaAndHeader(data: payload, compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try KDBXParser.parseWithMetaAndHeader(data: payload, compositeKey: oldKey, sessionKey: SymmetricKey(size: .bits256)))
        XCTAssertEqual(try Data(contentsOf: cacheURL), original)
        XCTAssertEqual(vm.compositeKey, oldKey)
        XCTAssertNil(storedKeys.newKey)
        XCTAssertEqual(transport.effects.uploads.count, 1)
        _ = try await CloudDatabaseSaver.deliver(marker, reference: reference, environment: saver)
        XCTAssertEqual(transport.effects.uploads.count, 1)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)), payload)
        XCTAssertEqual(try Data(contentsOf: cacheURL), original)
    }

    func testChangeMasterKeyWhenReadOnlyThrowsWithoutSaving() async throws {
        var reference = try makeReference()
        reference.isReadOnly = true
        DatabaseListStore.testUpsert(reference)
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            reference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)

        await assertChangeMasterKeyThrows(.databaseIsReadOnly, on: vm, newPassword: "rotated")
        XCTAssertFalse(localSaverCalls.didCall)
    }

    func testChangeMasterKeyOnLegacyKDBX31ThrowsReadOnly() async throws {
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            reference: try TestDatabaseSupport.makeReference(for: legacyFixtureURL()),
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)

        await assertChangeMasterKeyThrows(.databaseIsReadOnly, on: vm, newPassword: "rotated")
        XCTAssertFalse(localSaverCalls.didCall)
    }

    func testChangeMasterKeyWhileLockedThrowsSessionUnavailable() async throws {
        let vm = try makeViewModel()

        await assertChangeMasterKeyThrows(.sessionUnavailable, on: vm, newPassword: "rotated")
    }

    func testChangeMasterKeyWithDirtyDraftThrowsUnsavedChanges() async throws {
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved Before Rekey")

        await assertChangeMasterKeyThrows(.unsavedChanges, on: vm, newPassword: "rotated")
        XCTAssertFalse(localSaverCalls.didCall)
        XCTAssertNotNil(vm.draft)
    }

    func testChangeMasterKeyWhileSaveInFlightThrowsSaveInProgress() async throws {
        let gate = SaveGate()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, openTimeSHA512, _, _, _ in
                await gate.signalStarted()
                await gate.waitUntilOpen()
                return .saved(newSHA512: openTimeSHA512)
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "In Flight Entry")

        let save = Task { try await vm.save() }
        await gate.waitUntilStarted()

        await assertChangeMasterKeyThrows(.saveInProgress, on: vm, newPassword: "rotated")

        await gate.open()
        try await save.value
    }

    func testChangeMasterKeyWithEmptyCredentialsThrowsMissingKeyComponent() async throws {
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)

        await assertChangeMasterKeyThrows(.missingKeyComponent, on: vm, newPassword: nil)
        await assertChangeMasterKeyThrows(.missingKeyComponent, on: vm, newPassword: "")
        XCTAssertFalse(localSaverCalls.didCall)
    }

    func testChangeMasterKeyCloudWithPendingUploadMarkersThrows() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        let fixtureData = try Data(contentsOf: fixtureURL())
        let cloudSaverCalls = CallTracker()
        let vm = try makeViewModel(
            reference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: fixtureData,
                    status: .current
                )
            },
            cloudSaveOperation: { _, _, _, _, _, _, _, _ in
                cloudSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            },
            pendingUploadMarkerCheck: { _ in true }
        )

        await vm.unlock(password: fixturePassword)

        await assertChangeMasterKeyThrows(.pendingUploadsExist, on: vm, newPassword: "rotated")
        XCTAssertFalse(cloudSaverCalls.didCall)
    }

    func testChangeMasterKeyConflictThrowsAndLeavesSessionUnchanged() async throws {
        let storedKeyStores = CallTracker()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
            },
            storedKeyPresenceCheck: { _ in true },
            storedKeyStoreOperation: { _, _ in storedKeyStores.recordCall() }
        )

        await vm.unlock(password: fixturePassword)
        let oldCompositeKey = vm.compositeKey
        let oldHash = vm.openTimeSHA512

        await assertChangeMasterKeyThrows(.conflict, on: vm, newPassword: "rotated")

        XCTAssertEqual(vm.compositeKey, oldCompositeKey)
        XCTAssertEqual(vm.openTimeSHA512, oldHash)
        XCTAssertNil(vm.saveConflict, "A rekey conflict must not enter the conflict-copy machinery.")
        XCTAssertFalse(vm.isSaving)
        XCTAssertFalse(storedKeyStores.didCall)
    }

    func testRekeyOfOneSessionPreservesTheOthersSavedKeyAndQuickUnlock() async throws {
        let previousInterval = SettingsService.quickUnlockPasswordInterval
        SettingsService.quickUnlockPasswordInterval = .never
        defer { SettingsService.quickUnlockPasswordInterval = previousInterval }
        let firstReference = try makeReference(autoFillEnabled: false)
        let secondURL = try makeRelinkTarget(copying: fixtureURL())
        defer { try? FileManager.default.removeItem(at: secondURL.deletingLastPathComponent()) }
        let secondReference = try TestDatabaseSupport.makeReference(for: secondURL, autoFillEnabled: false)
        defer {
            QuickUnlockKeychain.removeMasterKeyEntry(for: firstReference.id)
            QuickUnlockKeychain.removeMasterKeyEntry(for: secondReference.id)
        }
        let originalKey = try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil)
        let keys = OSAllocatedUnfairLock(initialState: [
            firstReference.id: originalKey, secondReference.id: originalKey
        ])
        let expressRemovals = OSAllocatedUnfairLock(initialState: [UUID]())
        let makeSession: @MainActor (DatabaseReference) -> DatabaseViewModel = { reference in
            DatabaseViewModel(
                databaseReference: reference,
                localSaveOperation: { draft, reference, key, hash, reconciled, newKey, settings in
                    try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                        openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                        newCompositeKey: newKey, encryptionSettings: settings)
                },
                biometricCompositeKeyOperation: { reference, _ in
                    QuickUnlockKeys(storedKey: try XCTUnwrap(keys.withLock { $0[reference.id] }))
                },
                localReadKeyPersistOperation: { _, _, _ in false },
                expressUnlockKeySaveOperation: { _, reference in
                    expressRemovals.withLock { $0.append(reference.id) }
                },
                storedKeyPresenceCheck: { reference in keys.withLock { $0[reference.id] != nil } },
                storedKeyStoreOperation: { key, reference in keys.withLock { $0[reference.id] = key } },
                storedKeyDeleteOperation: { reference in
                    keys.withLock { _ = $0.removeValue(forKey: reference.id) }
                }
            )
        }
        let first = makeSession(firstReference)
        let second = makeSession(secondReference)
        defer { first.lock(); second.lock() }
        let store = DatabaseSessionStore()
        store.adopt(first)
        store.adopt(second)
        await first.unlock(password: fixturePassword)
        await second.unlock(password: fixturePassword)
        XCTAssertEqual(first.state, .unlocked)
        XCTAssertEqual(second.state, .unlocked)
        let secondKey = second.compositeKey
        let secondCycle = second.lockCycleID
        let secondHash = second.openTimeSHA512
        let enteredAt = Date.now.addingTimeInterval(-7 * 86_400)
        QuickUnlockKeychain.recordMasterKeyEntry(for: secondReference.id, at: enteredAt)
        expressRemovals.withLock { $0.removeAll() }

        if !first.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(first.databaseReference) }

        try await first.changeMasterKey(
            newPassword: "rotated-master", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil
        )

        XCTAssertEqual(keys.withLock { $0[firstReference.id] },
                       try KDBXCrypto.compositeKey(password: "rotated-master", keyFileData: nil))
        XCTAssertEqual(keys.withLock { $0[secondReference.id] }, originalKey)
        XCTAssertEqual(expressRemovals.withLock { $0 }, [firstReference.id])
        XCTAssertEqual(second.state, .unlocked)
        XCTAssertEqual(second.compositeKey, secondKey)
        XCTAssertEqual(second.lockCycleID, secondCycle)
        XCTAssertEqual(second.openTimeSHA512, secondHash)
        XCTAssertTrue(QuickUnlockKeychain.isMasterKeyDue(
            for: secondReference.id, interval: .fourteenDays, now: enteredAt.addingTimeInterval(15 * 86_400)
        ))
        second.lock()
        let outcome = await second.unlockWithBiometrics()
        XCTAssertEqual(outcome, .unlocked)
        XCTAssertEqual(second.compositeKey, originalKey)
    }

    func testChangeMasterKeyRefreshesStoredKeyOnlyWhenOneWasStored() async throws {
        let storedKeys = RekeyedKeyCapture()
        let deletions = CallTracker()
        let vm = try makeViewModel(
            storedKeyPresenceCheck: { _ in true },
            storedKeyStoreOperation: { key, _ in storedKeys.record(oldKey: nil, newKey: key) },
            storedKeyDeleteOperation: { _ in deletions.recordCall() }
        )

        await vm.unlock(password: fixturePassword)
        if !vm.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(vm.databaseReference) }
        try await vm.changeMasterKey(
            newPassword: "rotated-master",
            newKeyFileData: nil,
            newKeyFileBookmarkData: nil,
            newKeyFileFilename: nil
        )

        XCTAssertEqual(
            storedKeys.newKey,
            try KDBXCrypto.compositeKey(password: "rotated-master", keyFileData: nil)
        )
        XCTAssertFalse(deletions.didCall)
    }

    func testChangeMasterKeyWithoutStoredKeyDoesNotStoreOne() async throws {
        let storedKeyStores = CallTracker()
        let vm = try makeViewModel(
            storedKeyPresenceCheck: { _ in false },
            storedKeyStoreOperation: { _, _ in storedKeyStores.recordCall() }
        )

        await vm.unlock(password: fixturePassword)
        if !vm.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(vm.databaseReference) }
        try await vm.changeMasterKey(
            newPassword: "rotated-master",
            newKeyFileData: nil,
            newKeyFileBookmarkData: nil,
            newKeyFileFilename: nil
        )

        XCTAssertFalse(storedKeyStores.didCall)
    }

    func testChangeMasterKeyDeletesStoredKeyWhenRefreshFails() async throws {
        let deletions = CallTracker()
        let vm = try makeViewModel(
            storedKeyPresenceCheck: { _ in true },
            storedKeyStoreOperation: { _, _ in
                throw KeychainService.KeychainError.storeFailed(-1)
            },
            storedKeyDeleteOperation: { _ in deletions.recordCall() }
        )

        await vm.unlock(password: fixturePassword)
        if !vm.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(vm.databaseReference) }
        try await vm.changeMasterKey(
            newPassword: "rotated-master",
            newKeyFileData: nil,
            newKeyFileBookmarkData: nil,
            newKeyFileFilename: nil
        )

        XCTAssertTrue(deletions.didCall, "A failed re-store must drop the stale stored key.")
    }

    func testChangeMasterKeyCloudRekeyAppliedRemotelyStillRefreshesStoredKey() async throws {
        try await exerciseConfirmedCloudRekeyRecovery(.normal)
    }

    func testConfirmedCloudRekeyRecoveryDoesNotResurrectLockedOrRetiredSessions() async throws {
        try await exerciseConfirmedCloudRekeyRecovery(.locked)
        DatabaseListStore.clearAll()
        try await exerciseConfirmedCloudRekeyRecovery(.retired)
    }

    func testConfirmedCloudRekeyRecoveryDoesNotPublishAfterAnotherAction() async throws {
        try await exerciseConfirmedCloudRekeyRecovery(.otherAction)
    }

    func testConfirmedCloudRekeyRevocationDuringPublicationRejectsKeyEffects() async throws {
        try await exerciseConfirmedCloudRekeyRecovery(.duringPublication)
    }

    func testConfirmedCloudRekeyRecoveryRejectsChangedEpoch() async throws {
        try await exerciseConfirmedCloudRekeyRecovery(.changedEpoch)
    }

    private enum RecoveryCase { case normal, locked, retired, otherAction, duringPublication, changedEpoch }

    private func exerciseConfirmedCloudRekeyRecovery(_ scenario: RecoveryCase) async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let original = try Data(contentsOf: fixtureURL())
        try DatabaseListStore.cacheDatabaseCopy(original, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let storedKeys = RekeyedKeyCapture()
        let effects = OSAllocatedUnfairLock(initialState: 0)
        let pause = KeyPublicationPause()
        let publicationFailed = XCTestExpectation(description: "revoked recovery publication returned")
        var publicationIO = DatabaseListStore.KeyCommitPublicationIO()
        let nativeRead = publicationIO.read
        if scenario == .duringPublication {
            publicationIO.read = { url in try pause.wait(); return try nativeRead(url) }
            publicationIO.didFinish = { pause.finished.fulfill() }
        }
        defer { pause.resume() }
        let transport = CloudJournalTransport(remote: original, revision: "rev-A",
            response: .init(modifiedDate: .now, contentHash: nil, size: 0, rev: "rev-B"))
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = { _ in try transport.metadata(byteCount: original.count) }
        environment.downloadRemoteData = { _ in transport.download(fallback: original) }
        environment.upload = { _, bytes, rev, _ in try await transport.upload(bytes, revision: rev) }
        environment.revisionIdentifiesContent = { _, _ in false }
        let recovery = environment
        environment.rekeyReplacementIO.stage = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let faulty = environment
        let vm = try makeViewModel(reference: reference, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: cacheURL, data: original, status: .current)
        }, localPublicationFailure: { phase, _ in
            if scenario == .duringPublication && phase == "cloud-rekey-recovery-publication" { publicationFailed.fulfill() }
        }, keyCommitPublicationIO: publicationIO, cloudSaveOperation: { draft, reference, key, sha, remoteSHA, rev, newKey, settings in
            try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: remoteSHA, expectedRev: rev,
                kdfPolicy: .mainApp, newCompositeKey: newKey, encryptionSettings: settings, environment: faulty)
        }, expressUnlockKeySaveOperation: { _, _ in effects.withLock { $0 += 1 } },
           storedKeyPresenceCheck: { _ in true },
           storedKeyStoreOperation: { key, _ in effects.withLock { $0 += 1 }; storedKeys.record(oldKey: nil, newKey: key) })
        await vm.unlock(password: fixturePassword)
        let list = DatabaseListViewModel()
        let sessions = DatabaseSessionStore()
        sessions.adopt(vm)
        sessions.installListHooks(on: list)
        effects.withLock { $0 = 0 }
        let oldKey = try XCTUnwrap(vm.compositeKey)
        do {
            try await vm.changeMasterKey(newPassword: "cloud-rotated", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            XCTFail("Expected local reconciliation failure")
        } catch is CloudSaveRecoveryWarning { }
        let oldSHA = vm.openTimeSHA512
        let oldReference = vm.databaseReference
        let marker = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertNotNil(marker.marker.confirmedAt)
        let payload = try PendingUploadQueue.readImmutablePayload(marker)
        XCTAssertEqual(transport.effects.uploads.count, 1)
        XCTAssertEqual(transport.effects.uploads.first?.bytes, payload)
        XCTAssertEqual(try Data(contentsOf: cacheURL), original)
        CloudDatabaseSaver.RekeyTicket.complete(UUID())
        await Task.yield()
        XCTAssertNil(storedKeys.newKey)
        switch scenario {
        case .locked:
            vm.lock()
        case .retired:
            let store = DatabaseSessionStore()
            store.adopt(vm)
            XCTAssertTrue(store.retire(reference.id, force: true))
            XCTAssertNil(store.session(for: reference.id))
        case .otherAction:
            vm.discardDraft()
        case .changedEpoch:
            let observedReference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            let observed = try XCTUnwrap(observedReference.cloudSyncMetadata)
            let foreignEpoch = UUID()
            guard case .published = DatabaseListStore.compareAndUpdateCloudSyncMetadata(for: reference.id,
                ifUnchangedFrom: observed, observedReference: observedReference, mutate: { $0.keyEpoch = foreignEpoch }) else {
                return XCTFail("The competing epoch must be durably published")
            }
            let changed = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            XCTAssertEqual(changed.cloudSyncMetadata?.keyEpoch, foreignEpoch)
            XCTAssertEqual(changed.cloudSyncMetadata?.localHeadOperationID, observed.localHeadOperationID)
            XCTAssertEqual(changed.lastMasterKeyChangeAt, observedReference.lastMasterKeyChangeAt)
            XCTAssertThrowsError(try CloudDatabaseSaver.recoverConfirmed(marker, reference: reference, environment: recovery))
            XCTAssertNil(storedKeys.newKey)
            XCTAssertEqual(vm.compositeKey, oldKey)
            XCTAssertEqual(try Data(contentsOf: cacheURL), original)
            XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).count, 1)
            vm.lock()
            return
        case .normal, .duringPublication: break
        }
        guard case .saved? = try CloudDatabaseSaver.recoverConfirmed(marker, reference: reference, environment: recovery) else {
            return XCTFail("Confirmed remote rekey must reconcile without upload")
        }
        list.reload()
        let newKey = try KDBXCrypto.compositeKey(password: "cloud-rotated", keyFileData: nil)
        if scenario == .duringPublication {
            await fulfillment(of: [pause.entered], timeout: 15)
            CloudDatabaseSaver.RekeyTicket.complete(marker.id)
            await Task.yield()
            vm.discardDraft()
            pause.resume()
            await fulfillment(of: [pause.finished, publicationFailed], timeout: 15)
            XCTAssertEqual(effects.withLock { $0 }, 0)
            XCTAssertEqual(storedKeys.writeCount, 0)
            XCTAssertEqual(vm.compositeKey, oldKey)
            XCTAssertEqual(vm.openTimeSHA512, oldSHA)
            XCTAssertEqual(vm.databaseReference, oldReference)
            XCTAssertEqual(try Data(contentsOf: cacheURL), payload)
            XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
            XCTAssertEqual(transport.effects.uploads.count, 1)
            vm.lock()
            return
        }
        if scenario != .normal {
            await Task.yield()
            if scenario == .otherAction {
                XCTAssertEqual(vm.state, .unlocked)
                XCTAssertEqual(vm.compositeKey, oldKey)
                vm.lock()
            } else {
                XCTAssertEqual(vm.state, .locked)
                XCTAssertNil(vm.compositeKey)
            }
            XCTAssertNil(storedKeys.newKey)
            XCTAssertEqual(try Data(contentsOf: cacheURL), payload)
            XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
            return
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while vm.compositeKey != newKey && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(transport.effects.uploads.count, 1)
        XCTAssertEqual(try Data(contentsOf: cacheURL), payload)
        _ = try KDBXParser.parseWithMetaAndHeader(data: payload, compositeKey: newKey, sessionKey: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try KDBXParser.parseWithMetaAndHeader(data: payload, compositeKey: oldKey, sessionKey: SymmetricKey(size: .bits256)))
        let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        XCTAssertNotEqual(current.cloudSyncMetadata?.keyEpoch, reference.cloudSyncMetadata?.keyEpoch)
        XCTAssertEqual(current.expectedCloudRevision, "rev-B")
        XCTAssertNil(current.keyFileBookmarkData)
        XCTAssertNil(current.keyFileFilename)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(storedKeys.newKey, newKey, "The recovered owner must publish the current key")
        XCTAssertEqual(vm.compositeKey, newKey, "The still-unlocked session must track the recovered ciphertext")
        CloudDatabaseSaver.RekeyTicket.complete(marker.id)
        await Task.yield()
        XCTAssertEqual(storedKeys.writeCount, 1)
        vm.lock()
    }

    func testChangeMasterKeySavesDraftThatGrewDuringRekey() async throws {
        final class Box: @unchecked Sendable {
            var growDraft: (@MainActor () -> Void)?
            var followUpDidRun = false
        }
        let box = Box()
        let vm = try makeViewModel(
            localSaveOperation: { draft, reference, key, hash, reconciled, newCompositeKey, settings in
                if newCompositeKey != nil {
                    // An edit lands while the rekey save is in flight.
                    await MainActor.run { box.growDraft?() }
                }
                let result = try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                    openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                    newCompositeKey: newCompositeKey, encryptionSettings: settings)
                if newCompositeKey == nil { await MainActor.run { box.followUpDidRun = true } }
                return result
            }
        )
        box.growDraft = { [weak vm, weak self] in
            guard let vm, let self else { return }
            vm.draft = try? self.makeDirtyDraft(from: vm, entryTitle: "Mid-Rekey Entry")
        }

        await vm.unlock(password: fixturePassword)
        if !vm.databaseReference.isCloudBacked { DatabaseListStore.testUpsert(vm.databaseReference) }
        try await vm.changeMasterKey(
            newPassword: "rotated-master",
            newKeyFileData: nil,
            newKeyFileBookmarkData: nil,
            newKeyFileFilename: nil
        )

        // The flush runs in a follow-up task once `isSaving` clears.
        let completionDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while (!box.followUpDidRun || vm.isSaving || vm.draft != nil), ContinuousClock.now < completionDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(vm.isSaving, "The follow-up must complete its state application before the fixture is cleared")
        XCTAssertTrue(box.followUpDidRun, "An edit applied during the rekey must be saved afterwards")
        XCTAssertNil(vm.draft)
    }

    // MARK: - Password import (#157)

    private func importDrafts() throws -> [EntryDraftPayload] {
        let csv = """
        Title,URL,Username,Password,Notes,OTPAuth
        Imported One,https://one.example,one-user,"one,secret",note one,otpauth://totp/One?secret=JBSWY3DPEHPK3PXP
        Imported Two,https://two.example,two-user,two-secret,,

        """
        return try ApplePasswordsCSVImporter.preview(from: Data(csv.utf8)).items.map(\.draft)
    }

    func testImportEntriesAddsEveryEntryToTheGroupInOneSave() async throws {
        let saved = SavedDraftCapture()
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, _, _, _, _ in
                saved.record(draft)
                return .saved(newSHA512: Data("imported-hash".utf8))
            }
        )
        await vm.unlock(password: fixturePassword)
        let sessionKey = try XCTUnwrap(vm.sessionKey)
        let groupID = try XCTUnwrap(vm.visibleRootGroupID)
        let entriesBefore = try XCTUnwrap(vm.visibleRootGroup?.allEntries)

        let outcome = try await vm.importEntries(try importDrafts(), into: groupID)

        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(saved.drafts.count, 1, "one save for the whole import")
        let draft = try XCTUnwrap(saved.drafts.first)
        XCTAssertEqual(draft.pendingEdits.count, 2)
        XCTAssertNil(vm.draft)
        XCTAssertEqual(vm.openTimeSHA512, Data("imported-hash".utf8))

        let group = try XCTUnwrap(vm.group(withID: groupID))
        let one = try XCTUnwrap(group.entries.first { $0.title == "Imported One" })
        XCTAssertEqual(one.username, "one-user")
        XCTAssertEqual(one.url, "https://one.example")
        XCTAssertEqual(one.notes, "note one")
        XCTAssertEqual(try one.password.decrypt(using: sessionKey), "one,secret")
        XCTAssertEqual(one.otpURL, "otpauth://totp/One?secret=JBSWY3DPEHPK3PXP")
        XCTAssertNotNil(one.totpConfig)
        XCTAssertNotNil(group.entries.first { $0.title == "Imported Two" })

        let entriesAfter = try XCTUnwrap(vm.visibleRootGroup?.allEntries)
        XCTAssertEqual(entriesAfter.count, entriesBefore.count + 2)
        for entry in entriesBefore {
            XCTAssertEqual(vm.entry(withID: entry.id)?.title, entry.title, "existing entries are left alone")
        }
    }

    func testImportEntriesReportsAConflictAndKeepsTheEntriesInTheDraft() async throws {
        let remoteData = Data("remote".utf8)
        let remoteHash = FileDigest.sha512(remoteData)
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: remoteHash, remoteData: remoteData)
            }
        )
        await vm.unlock(password: fixturePassword)
        let groupID = try XCTUnwrap(vm.visibleRootGroupID)

        let outcome = try await vm.importEntries(try importDrafts(), into: groupID)

        XCTAssertEqual(outcome, .awaitingConflictResolution)
        XCTAssertNotNil(vm.saveConflict)
        XCTAssertEqual(vm.draft?.pendingEdits.count, 2, "the conflict alert still has the entries to merge or save as a copy")
    }

    func testImportEntriesReportsAFailedSaveWithoutThrowingAndKeepsTheEntriesStaged() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
        )
        await vm.unlock(password: fixturePassword)
        let groupID = try XCTUnwrap(vm.visibleRootGroupID)

        let outcome = try await vm.importEntries(try importDrafts(), into: groupID)

        guard case .saveFailed = outcome else {
            return XCTFail("expected a save failure outcome, got \(outcome)")
        }
        XCTAssertEqual(vm.draft?.pendingEdits.count, 2, "Retry Save still has the entries to write")
        XCTAssertTrue(vm.isDirty)
    }

    func testImportEntriesRefusesAReadOnlyDatabaseWithoutTouchingTheDraft() async throws {
        var reference = try makeReference()
        reference.isReadOnly = true
        DatabaseListStore.testUpsert(reference)
        let saved = SavedDraftCapture()
        let vm = try makeViewModel(
            reference: reference,
            localSaveOperation: { draft, _, _, _, _, _, _ in
                saved.record(draft)
                return .saved(newSHA512: Data())
            }
        )
        await vm.unlock(password: fixturePassword)
        let groupID = try XCTUnwrap(vm.visibleRootGroupID)

        do {
            _ = try await vm.importEntries(try importDrafts(), into: groupID)
            XCTFail("a read-only database must refuse the import")
        } catch {
            XCTAssertEqual(error as? SaveError, .databaseIsReadOnly)
        }
        XCTAssertNil(vm.draft)
        XCTAssertTrue(saved.drafts.isEmpty)
    }

    func testImportEntriesRefusesTheRecycleBinItsSubgroupsAndMissingGroups() async throws {
        let saved = SavedDraftCapture()
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, _, _, _, _ in
                saved.record(draft)
                return .saved(newSHA512: Data())
            }
        )
        await vm.unlock(password: fixturePassword)
        let rootID = try XCTUnwrap(vm.visibleRootGroupID)
        try vm.createGroup(named: "Import Bin Child", in: rootID)
        let child = try XCTUnwrap(vm.visibleRootGroup?.groups.first { $0.name == "Import Bin Child" })
        try vm.deleteGroup(child.id, sendToRecycleBin: true)
        let recycleBinID = try XCTUnwrap(vm.currentRootGroup?.recycleBinUUID)
        let pendingBefore = vm.draft?.pendingEdits

        for groupID in [recycleBinID, child.id, UUID()] {
            do {
                _ = try await vm.importEntries(try importDrafts(), into: groupID)
                XCTFail("import into \(groupID) must be refused")
            } catch {
                XCTAssertEqual(error as? DatabaseViewModel.PasswordImportFailure, .destinationUnavailable)
            }
        }
        XCTAssertEqual(vm.draft?.pendingEdits, pendingBefore)
        XCTAssertTrue(saved.drafts.isEmpty)
    }

    func testImportEntriesDropsEntriesBuiltOnATreeThatChangedMeanwhile() async throws {
        let gate = InFlightSaveGate()
        let saved = SavedDraftCapture()
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, _, _, _, _ in
                saved.record(draft)
                return .saved(newSHA512: Data())
            },
            importStagingOperation: { base, drafts, groupID in
                await gate.parkFirstCall()
                return try await DatabaseViewModel.stageImportedEntries(base, drafts, groupID)
            }
        )
        await vm.unlock(password: fixturePassword)
        let groupID = try XCTUnwrap(vm.visibleRootGroupID)
        let drafts = try importDrafts()
        let importTask = Task { try await vm.importEntries(drafts, into: groupID) }
        do {
            try await gate.firstCallStarted(for: importTask)

            try vm.createGroup(named: "Edited Meanwhile", in: groupID)
            await gate.releaseFirstCall()

            do {
                _ = try await importTask.value
                XCTFail("entries built on the replaced tree must not be saved")
            } catch {
                XCTAssertEqual(error as? DatabaseViewModel.PasswordImportFailure, .databaseChanged)
            }
            XCTAssertEqual(
                vm.draft?.pendingEdits,
                [.createGroup(parentGroupID: groupID, name: "Edited Meanwhile")],
                "the edit made meanwhile survives and nothing is imported"
            )
            XCTAssertTrue(saved.drafts.isEmpty)
        } catch {
            await gate.releaseFirstCall()
            _ = await importTask.result
            throw error
        }
    }

    func testImportEntriesDropsEntriesWhenTheSessionLocksMeanwhile() async throws {
        let gate = InFlightSaveGate()
        let saved = SavedDraftCapture()
        let vm = try makeViewModel(
            localSaveOperation: { draft, _, _, _, _, _, _ in
                saved.record(draft)
                return .saved(newSHA512: Data())
            },
            importStagingOperation: { base, drafts, groupID in
                await gate.parkFirstCall()
                return try await DatabaseViewModel.stageImportedEntries(base, drafts, groupID)
            }
        )
        await vm.unlock(password: fixturePassword)
        let groupID = try XCTUnwrap(vm.visibleRootGroupID)
        let drafts = try importDrafts()
        let importTask = Task { try await vm.importEntries(drafts, into: groupID) }
        do {
            try await gate.firstCallStarted(for: importTask)

            vm.lock()
            await gate.releaseFirstCall()

            do {
                _ = try await importTask.value
                XCTFail("a locked session must not receive the entries")
            } catch {
                XCTAssertEqual(error as? DatabaseViewModel.PasswordImportFailure, .sessionUnavailable)
            }
            XCTAssertNil(vm.draft)
            XCTAssertTrue(saved.drafts.isEmpty)
        } catch {
            await gate.releaseFirstCall()
            _ = await importTask.result
            throw error
        }
    }

    func testImportEntriesNeedsAnUnlockedSession() async throws {
        let vm = try makeViewModel()

        do {
            _ = try await vm.importEntries(try importDrafts(), into: UUID())
            XCTFail("a locked session must refuse the import")
        } catch {
            XCTAssertEqual(error as? DatabaseViewModel.PasswordImportFailure, .sessionUnavailable)
        }
    }

    func testImportDuplicateCandidatesLeaveOutTheRecycleBin() async throws {
        let vm = try makeViewModel()
        await vm.unlock(password: fixturePassword)
        let entries = try XCTUnwrap(vm.visibleRootGroup?.allEntries)
        let recycled = try XCTUnwrap(entries.first)
        let kept = try XCTUnwrap(entries.dropFirst().first)

        try vm.deleteEntry(recycled.id, sendToRecycleBin: true)
        let candidates = vm.importDuplicateCandidates

        XCTAssertTrue(candidates.contains(.init(title: kept.title, username: kept.username, url: kept.url)))
        XCTAssertFalse(candidates.contains(.init(title: recycled.title, username: recycled.username, url: recycled.url)))
        let liveEntries = try XCTUnwrap(vm.currentRootGroup?.allEntries)
            .filter { vm.isEntryInRecycleBin(entryID: $0.id) == false }
        XCTAssertEqual(candidates.count, liveEntries.count)
    }

    // MARK: - Change encryption settings (#98)

    func testChangeEncryptionSettingsRoutesChangeThroughLocalSaveUnderTheSameKey() async throws {
        let capture = EncryptionSettingsCapture()
        let savedHash = Data("re-encrypted-hash".utf8)
        let vm = try makeViewModel(
            localSaveOperation: { _, _, compositeKey, _, _, newCompositeKey, encryptionSettings in
                capture.record(compositeKey: compositeKey, newCompositeKey: newCompositeKey, change: encryptionSettings)
                return .saved(newSHA512: savedHash)
            }
        )

        await vm.unlock(password: fixturePassword)
        let compositeKey = try XCTUnwrap(vm.compositeKey)

        try await vm.changeEncryptionSettings(cipher: .chacha20, keyDerivation: .argon2id(.maximum), isCompressed: false)

        let change = try XCTUnwrap(capture.change)
        XCTAssertEqual(change.cipherID, KDBXOuterCipher.chaCha20.uuid)
        XCTAssertEqual(change.compressionFlags, 0)
        XCTAssertEqual(change.kdfParameters?.bytes("$UUID"), KDBXKeyDerivation.Algorithm.argon2id.uuid)
        XCTAssertEqual(change.kdfParameters?.uint64("I"), DatabaseCreationKDFPreset.maximum.iterations)
        XCTAssertEqual(change.kdfParameters?.uint64("M"), DatabaseCreationKDFPreset.maximum.memoryBytes)
        XCTAssertEqual(capture.compositeKey, compositeKey)
        XCTAssertNil(capture.newCompositeKey, "A settings change must not rekey.")
        XCTAssertEqual(vm.compositeKey, compositeKey)
        XCTAssertEqual(vm.openTimeSHA512, savedHash)
        XCTAssertFalse(vm.isSaving)
        XCTAssertState(vm.state, is: .unlocked)
    }

    func testChangeEncryptionSettingsWritesAESKDFParameters() async throws {
        let capture = EncryptionSettingsCapture()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, compositeKey, _, _, newCompositeKey, encryptionSettings in
                capture.record(compositeKey: compositeKey, newCompositeKey: newCompositeKey, change: encryptionSettings)
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        try await vm.changeEncryptionSettings(cipher: nil, keyDerivation: .aesKDF(rounds: 250_000), isCompressed: nil)

        let change = try XCTUnwrap(capture.change)
        XCTAssertNil(change.cipherID, "AES-KDF is a key derivation; the cipher stays as it was")
        XCTAssertNil(change.compressionFlags)
        XCTAssertEqual(change.kdfParameters?.bytes("$UUID"), KDBXKeyDerivation.Algorithm.aesKDF.uuid)
        XCTAssertEqual(change.kdfParameters?.uint64("R"), 250_000)
        XCTAssertEqual((change.kdfParameters?.bytes("S"))?.count, 32)
        XCTAssertNil(capture.newCompositeKey, "A settings change must not rekey.")
    }

    func testChangeEncryptionSettingsLeavesUnchosenFieldsNil() async throws {
        let capture = EncryptionSettingsCapture()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, compositeKey, _, _, newCompositeKey, encryptionSettings in
                capture.record(compositeKey: compositeKey, newCompositeKey: newCompositeKey, change: encryptionSettings)
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        try await vm.changeEncryptionSettings(cipher: nil, keyDerivation: nil, isCompressed: true)

        let change = try XCTUnwrap(capture.change)
        XCTAssertNil(change.cipherID)
        XCTAssertNil(change.kdfParameters)
        XCTAssertEqual(change.compressionFlags, 1)
    }

    func testChangeEncryptionSettingsWithNothingToChangeDoesNotSave() async throws {
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        try await vm.changeEncryptionSettings(cipher: nil, keyDerivation: nil, isCompressed: nil)

        XCTAssertFalse(localSaverCalls.didCall)
    }

    func testChangeEncryptionSettingsCloudAdoptsTheUploadedRevision() async throws {
        try await exerciseCloudSettingsPublication(foreignHead: false)
    }

    func testChangeEncryptionSettingsCloudRejectsForeignPublishedHead() async throws {
        try await exerciseCloudSettingsPublication(foreignHead: true)
    }

    private func exerciseCloudSettingsPublication(foreignHead: Bool) async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        DatabaseListStore.testUpsert(reference)
        let fixtureData = try Data(contentsOf: fixtureURL())
        try DatabaseListStore.cacheDatabaseCopy(fixtureData, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let capture = EncryptionSettingsCapture()
        let keyEffects = OSAllocatedUnfairLock(initialState: 0)
        let transport = CloudJournalTransport(remote: fixtureData, revision: "rev-A",
            response: .init(modifiedDate: .now, contentHash: nil, size: 0, rev: "rev-B"))
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = { _ in try transport.metadata(byteCount: fixtureData.count) }
        environment.downloadRemoteData = { _ in transport.download(fallback: fixtureData) }
        environment.upload = { _, bytes, rev, _ in try await transport.upload(bytes, revision: rev) }
        environment.revisionIdentifiesContent = { _, _ in false }
        let saver = environment
        let vm = try makeViewModel(reference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(reference: reference, localURL: cacheURL, data: fixtureData, status: .current)
            }, cloudSaveOperation: { draft, reference, key, sha, remoteSHA, rev, newKey, settings in
                capture.record(compositeKey: key, newCompositeKey: newKey, change: settings, expectedRev: rev)
                let result = try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                    openTimeSHA512: sha, reconciledRemoteSHA512: remoteSHA, expectedRev: rev,
                    kdfPolicy: .mainApp, newCompositeKey: newKey, encryptionSettings: settings, environment: saver)
                let marker = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
                guard case .saved? = try await CloudDatabaseSaver.deliver(marker, reference: reference, environment: saver) else {
                    throw SaveError.saveContextUnavailable
                }
                if foreignHead {
                    let observedReference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
                    let observed = try XCTUnwrap(observedReference.cloudSyncMetadata)
                    guard case .published = DatabaseListStore.compareAndUpdateCloudSyncMetadata(for: reference.id,
                        ifUnchangedFrom: observed, observedReference: observedReference, mutate: { $0.localHeadOperationID = UUID() }) else {
                        throw SaveError.saveContextUnavailable
                    }
                }
                return result
            }, expressUnlockKeySaveOperation: { _, _ in keyEffects.withLock { $0 += 1 } })
        await vm.unlock(password: fixturePassword)
        keyEffects.withLock { $0 = 0 }
        if foreignHead {
            do {
                try await vm.changeEncryptionSettings(cipher: .chacha20, keyDerivation: nil, isCompressed: nil)
                XCTFail("A different head cannot authorize this key effect")
            } catch is CloudSaveRecoveryWarning { }
            XCTAssertEqual(keyEffects.withLock { $0 }, 0)
            XCTAssertEqual(transport.effects.uploads.count, 1)
            XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
            vm.lock()
            return
        }
        try await vm.changeEncryptionSettings(cipher: .chacha20, keyDerivation: nil, isCompressed: nil)
        XCTAssertEqual(keyEffects.withLock { $0 }, 1)
        let bytes = try Data(contentsOf: cacheURL)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: bytes,
            compositeKey: KDBXCrypto.compositeKey(password: fixturePassword), sessionKey: SymmetricKey(size: .bits256))
        XCTAssertEqual(parsed.header.cipherID, KDBXOuterCipher.chaCha20.uuid)
        XCTAssertEqual(capture.expectedRev, "rev-A")
        XCTAssertEqual(capture.change?.cipherID, KDBXOuterCipher.chaCha20.uuid)
        XCTAssertNil(capture.newCompositeKey)
        XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(bytes))
        XCTAssertEqual(transport.effects.uploads.count, 1)
        XCTAssertEqual(transport.effects.uploads.first?.bytes, bytes)
        XCTAssertEqual(transport.effects.uploads.first?.revision, "rev-A")
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(vm.databaseReference.expectedCloudRevision, "rev-B")
    }

    func testChangeEncryptionSettingsWhenReadOnlyThrowsWithoutSaving() async throws {
        var reference = try makeReference()
        reference.isReadOnly = true
        DatabaseListStore.testUpsert(reference)
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            reference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)

        await assertChangeEncryptionSettingsThrows(.databaseIsReadOnly, on: vm)
        XCTAssertFalse(localSaverCalls.didCall)
    }

    func testChangeEncryptionSettingsWhileLockedThrowsSessionUnavailable() async throws {
        let vm = try makeViewModel()

        await assertChangeEncryptionSettingsThrows(.sessionUnavailable, on: vm)
    }

    func testChangeEncryptionSettingsWithDirtyDraftThrowsUnsavedChanges() async throws {
        let localSaverCalls = CallTracker()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                localSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved Before Settings Change")

        await assertChangeEncryptionSettingsThrows(.unsavedChanges, on: vm)
        XCTAssertFalse(localSaverCalls.didCall)
        XCTAssertNotNil(vm.draft)
    }

    func testChangeEncryptionSettingsWhileSaveInFlightThrowsSaveInProgress() async throws {
        let gate = SaveGate()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, openTimeSHA512, _, _, _ in
                await gate.signalStarted()
                await gate.waitUntilOpen()
                return .saved(newSHA512: openTimeSHA512)
            }
        )

        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "In Flight Entry")

        let save = Task { try await vm.save() }
        await gate.waitUntilStarted()

        await assertChangeEncryptionSettingsThrows(.saveInProgress, on: vm)

        await gate.open()
        try await save.value
    }

    func testChangeEncryptionSettingsCloudWithPendingUploadMarkersThrows() async throws {
        let reference = makeCloudReference(remoteRev: "rev-A")
        let fixtureData = try Data(contentsOf: fixtureURL())
        let cloudSaverCalls = CallTracker()
        let vm = try makeViewModel(
            reference: reference,
            cloudSyncOperation: { reference, _ in
                CloudSyncResolution(
                    reference: reference,
                    localURL: DatabaseListStore.cacheLocation(for: reference),
                    data: fixtureData,
                    status: .current
                )
            },
            cloudSaveOperation: { _, _, _, _, _, _, _, _ in
                cloudSaverCalls.recordCall()
                return .saved(newSHA512: Data("saved".utf8))
            },
            pendingUploadMarkerCheck: { _ in true }
        )

        await vm.unlock(password: fixturePassword)

        await assertChangeEncryptionSettingsThrows(.pendingUploadsExist, on: vm)
        XCTAssertFalse(cloudSaverCalls.didCall)
    }

    func testChangeEncryptionSettingsConflictThrowsAndLeavesSessionUnchanged() async throws {
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, _ in
                .conflict(remoteSHA512: Data("remote".utf8), remoteData: Data("remote-data".utf8))
            }
        )

        await vm.unlock(password: fixturePassword)
        let oldHash = vm.openTimeSHA512

        await assertChangeEncryptionSettingsThrows(.conflict, on: vm)

        XCTAssertEqual(vm.openTimeSHA512, oldHash)
        XCTAssertNil(vm.saveConflict, "A settings conflict must not enter the conflict-copy machinery.")
        XCTAssertFalse(vm.isSaving)
    }

    func testChangeEncryptionSettingsSavesDraftThatGrewDuringTheChange() async throws {
        final class Box: @unchecked Sendable {
            var growDraft: (@MainActor () -> Void)?
            var followUpDidRun = false
        }
        let box = Box()
        let vm = try makeViewModel(
            localSaveOperation: { _, _, _, _, _, _, encryptionSettings in
                if encryptionSettings != nil {
                    await MainActor.run { box.growDraft?() }
                } else {
                    await MainActor.run { box.followUpDidRun = true }
                }
                return .saved(newSHA512: Data("re-encrypted-hash".utf8))
            }
        )
        box.growDraft = { [weak vm, weak self] in
            guard let vm, let self else { return }
            vm.draft = try? self.makeDirtyDraft(from: vm, entryTitle: "Mid-Change Entry")
        }

        await vm.unlock(password: fixturePassword)
        try await vm.changeEncryptionSettings(cipher: .chacha20, keyDerivation: nil, isCompressed: nil)

        let completionDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while (!box.followUpDidRun || vm.isSaving || vm.draft != nil), ContinuousClock.now < completionDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(vm.isSaving)
        XCTAssertTrue(box.followUpDidRun, "An edit applied during the settings change must be saved afterwards")
        XCTAssertNil(vm.draft)
    }

    private func assertChangeEncryptionSettingsThrows(
        _ expected: DatabaseViewModel.EncryptionSettingsError,
        on viewModel: DatabaseViewModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await viewModel.changeEncryptionSettings(cipher: .chacha20, keyDerivation: nil, isCompressed: nil)
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as DatabaseViewModel.EncryptionSettingsError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func assertChangeMasterKeyThrows(
        _ expected: DatabaseViewModel.RekeyError,
        on viewModel: DatabaseViewModel,
        newPassword: String?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await viewModel.changeMasterKey(
                newPassword: newPassword,
                newKeyFileData: nil,
                newKeyFileBookmarkData: nil,
                newKeyFileFilename: nil
            )
            XCTFail("Expected changeMasterKey to throw \(expected).", file: file, line: line)
        } catch let error as DatabaseViewModel.RekeyError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func makeViewModel(
        reference: DatabaseReference? = nil,
        cloudSyncOperation: @escaping DatabaseViewModel.CloudSyncOperation = { reference, progress in
            try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                progress: progress
            )
        },
        cloudRefreshOperation: @escaping DatabaseViewModel.CloudSyncOperation = { reference, progress in
            try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                honorsManualSyncPolicy: false,
                progress: progress
            )
        },
        localSaveOperation: @escaping DatabaseViewModel.LocalSaveOperation = { draft, reference, compositeKey, openTimeSHA512, reconciledRemoteSHA512, newCompositeKey, encryptionSettings in
            try await LocalDatabaseSaver.save(
                draft: draft,
                reference: reference,
                compositeKey: compositeKey,
                openTimeSHA512: openTimeSHA512,
                reconciledRemoteSHA512: reconciledRemoteSHA512,
                kdfPolicy: .mainApp,
                newCompositeKey: newCompositeKey,
                encryptionSettings: encryptionSettings
            )
        },
        localPublicationFailure: @escaping @Sendable (String, Error) -> Void = { _, _ in },
        keyCommitPublicationIO: DatabaseListStore.KeyCommitPublicationIO = .init(),
        cloudSaveOperation: @escaping DatabaseViewModel.CloudSaveOperation = { draft, reference, compositeKey, openTimeSHA512, reconciledRemoteSHA512, expectedRev, newCompositeKey, encryptionSettings in
            try await CloudDatabaseSaver.save(
                draft: draft,
                reference: reference,
                compositeKey: compositeKey,
                openTimeSHA512: openTimeSHA512,
                reconciledRemoteSHA512: reconciledRemoteSHA512,
                expectedRev: expectedRev,
                kdfPolicy: .mainApp,
                newCompositeKey: newCompositeKey,
                encryptionSettings: encryptionSettings
            )
        },
        conflictCopyEncryptionOperation: @escaping DatabaseViewModel.ConflictCopyEncryptionOperation = { draft, compositeKey, sourceData in
            try await DatabaseViewModel.encryptConflictCopy(
                draft: draft,
                compositeKey: compositeKey,
                sourceData: sourceData
            )
        },
        localConflictCopyOperation: @escaping DatabaseViewModel.LocalConflictCopyOperation = { reference, filename, bytes in
            try await Task.detached {
                let originalURL = DatabaseListStore.resolveDatabaseURL(for: reference) ?? DatabaseListStore.cacheLocation(for: reference)
                let destinationURL = originalURL.deletingLastPathComponent().appendingPathComponent(filename)
                try CoordinatedFileReader.writeData(
                    bytes,
                    to: destinationURL,
                    options: [.atomic, .completeFileProtection]
                )
            }.value
        },
        cloudConflictCopyOperation: @escaping DatabaseViewModel.CloudConflictCopyOperation = { reference, fileID, bytes, _ in
            guard let metadata = reference.cloudSyncMetadata,
                  let provider = CloudProviderRegistry.provider(for: metadata.provider) else {
                throw CloudProviderError.notAuthenticated
            }

            _ = try await provider.upload(
                accountId: metadata.accountId,
                fileId: fileID,
                data: bytes,
                expectedRev: nil,
                progress: { _ in }
            )
        },
        reloadOperation: @escaping DatabaseViewModel.ReloadOperation = DatabaseViewModel.reloadDatabase,
        biometricCompositeKeyOperation: @escaping DatabaseViewModel.BiometricCompositeKeyOperation = { reference, reason in
            let context = try await BiometricService.authenticate(reason: reason)
            return try QuickUnlockKeychain.retrieve(for: reference, context: context)
        },
        pendingUploadRecovery: PendingUploadRecovery.Environment = .live,
        expressUnlockKeySaveOperation: @escaping DatabaseViewModel.ExpressUnlockKeySaveOperation = { key, reference in
            QuickUnlockKeychain.replaceExpressKey(with: key, for: reference)
        },
        pendingUploadMarkerCheck: @escaping DatabaseViewModel.PendingUploadMarkerCheck = { reference in
            PendingUploadQueue.listMarkers(for: reference.id).isEmpty == false
        },
        storedKeyPresenceCheck: @escaping DatabaseViewModel.StoredKeyPresenceCheck = { reference in
            KeychainService.hasStoredKey(for: reference.id, legacyFilename: reference.legacyKeychainFilename)
        },
        storedKeyStoreOperation: @escaping DatabaseViewModel.StoredKeyStoreOperation = { compositeKey, reference in
            try KeychainService.storeCompositeKey(compositeKey, for: reference.id)
        },
        storedKeyDeleteOperation: @escaping DatabaseViewModel.StoredKeyDeleteOperation = { reference in
            KeychainService.deleteCompositeKey(for: reference.id)
        },
        deviceOwnerAuthAvailabilityCheck: @escaping DatabaseViewModel.DeviceOwnerAuthAvailabilityCheck = {
            BiometricService.canAuthenticateDeviceOwner
        },
        importStagingOperation: @escaping DatabaseViewModel.ImportStagingOperation = DatabaseViewModel.stageImportedEntries,
        conflictCopyDateProvider: @escaping @Sendable () -> Date = { .now },
        nowProvider: @escaping @Sendable () -> Date = { .now }
    ) throws -> DatabaseViewModel {
        let resolvedReference = if let reference {
            reference
        } else {
            try makeReference()
        }

        return DatabaseViewModel(
            databaseReference: resolvedReference,
            cloudSyncOperation: cloudSyncOperation,
            cloudRefreshOperation: cloudRefreshOperation,
            localPublicationFailure: localPublicationFailure,
            keyCommitPublicationIO: keyCommitPublicationIO,
            localSaveOperation: localSaveOperation,
            cloudSaveOperation: cloudSaveOperation,
            conflictCopyEncryptionOperation: conflictCopyEncryptionOperation,
            localConflictCopyOperation: localConflictCopyOperation,
            cloudConflictCopyOperation: cloudConflictCopyOperation,
            reloadOperation: reloadOperation,
            biometricCompositeKeyOperation: biometricCompositeKeyOperation,
            expressUnlockKeySaveOperation: expressUnlockKeySaveOperation,
            pendingUploadMarkerCheck: pendingUploadMarkerCheck,
            pendingUploadRecovery: pendingUploadRecovery,
            storedKeyPresenceCheck: storedKeyPresenceCheck,
            storedKeyStoreOperation: storedKeyStoreOperation,
            storedKeyDeleteOperation: storedKeyDeleteOperation,
            deviceOwnerAuthAvailabilityCheck: deviceOwnerAuthAvailabilityCheck,
            importStagingOperation: importStagingOperation,
            conflictCopyDateProvider: conflictCopyDateProvider,
            nowProvider: nowProvider
        )
    }

    private func makeCloudReference(remoteRev: String? = nil) -> DatabaseReference {
        DatabaseReference(
            id: UUID(),
            nickname: nil,
            filename: "vault.kdbx",
            bookmarkData: nil,
            keyFileBookmarkData: nil,
            keyFileFilename: nil,
            isQuickLaunch: false,
            lastOpenedAt: nil,
            addedAt: Date(timeIntervalSince1970: 50),
            colorTag: nil,
            legacyKeychainFilename: nil,
            source: .cloud(
                CloudSyncMetadata(
                    provider: CloudProviderKind.dropbox.rawValue,
                    accountId: "acct-1",
                    fileId: "/Vaults/vault.kdbx",
                    displayPath: "/Vaults/vault.kdbx",
                    remoteContentHash: nil,
                    remoteModifiedAt: nil,
                    remoteRev: remoteRev,
                    lastSyncedAt: nil,
                    lastSyncIssue: nil
                )
            )
        )
    }

    private func makeReference(autoFillEnabled: Bool = true) throws -> DatabaseReference {
        let reference = try TestDatabaseSupport.makeReference(for: fixtureURL(), autoFillEnabled: autoFillEnabled)
        DatabaseListStore.testUpsert(reference)
        return reference
    }

    /// A freshly created, already unlocked database — the cleanest route to a
    /// view model whose entire content the test controls.
    private func makeCreatedViewModel(displayName: String) async throws -> DatabaseViewModel {
        let created = try await DatabaseCreationService.create(
            request: DatabaseCreationRequest(
                displayName: displayName,
                destination: .appOnlyAcknowledged,
                password: "\(displayName) password"
            )
        )
        return DatabaseViewModel(createdDatabase: created)
    }

    /// An unlocked view model over an arbitrary in-memory tree, injected
    /// through the reload seam. This is the only way to put group tags in
    /// front of the view model: they are read-only (parsed from KDBX 4.1
    /// files), so neither `DatabaseCreationService` nor any KeeForge edit can
    /// author one.
    func testListPasswordStrengthStaysOffUntilChosenAndMatchesTheDetailRating() async throws {
        let key = SymmetricKey(size: .bits256)
        let weak = KPEntry(title: "Weak", password: try EncryptedValue.encrypt("hunter2", using: key))
        let strong = KPEntry(title: "Strong", password: try EncryptedValue.encrypt("t7#Qv!9zL2@xW4&mR8pK", using: key))
        let empty = KPEntry(title: "Passkey only")
        let reference = KPEntry(
            title: "Alias",
            password: try EncryptedValue.encrypt("{REF:P@I:\(weak.id.kdbxHexString)}", using: key)
        )
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: KPGroup(name: "Root", entries: [weak, strong, empty, reference]), key: key,
            bundle: Bundle(for: Self.self)
        )
        defer { session.lock() }

        session.showsPasswordStrengthInLists = false
        for entry in [weak, strong, empty, reference] {
            XCTAssertNil(session.listPasswordStrength(for: entry), "Off: \(entry.title)")
        }

        session.showsPasswordStrengthInLists = true
        XCTAssertEqual(session.listPasswordStrength(for: weak), PasswordStrengthEstimator.estimate("hunter2")?.level)
        XCTAssertEqual(session.listPasswordStrength(for: weak), .veryWeak)
        XCTAssertEqual(session.listPasswordStrength(for: strong),
                       PasswordStrengthEstimator.estimate("t7#Qv!9zL2@xW4&mR8pK")?.level)
        XCTAssertNil(session.listPasswordStrength(for: empty), "Nothing to rate")
        XCTAssertNil(session.listPasswordStrength(for: reference), "A row never resolves a protected reference")
    }

    func testListPasswordStrengthEndsWithTheLock() async throws {
        let key = SymmetricKey(size: .bits256)
        let entry = KPEntry(title: "Weak", password: try EncryptedValue.encrypt("hunter2", using: key))
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: KPGroup(name: "Root", entries: [entry]), key: key, bundle: Bundle(for: Self.self)
        )
        session.showsPasswordStrengthInLists = true
        XCTAssertEqual(session.listPasswordStrength(for: entry), .veryWeak)

        session.lock()

        XCTAssertNil(session.listPasswordStrength(for: entry))
    }

    private func makeInjectedViewModel(rootGroup: KPGroup) async throws -> DatabaseViewModel {
        let vm = try makeViewModel(
            reloadOperation: { reference, _ in
                DatabaseViewModel.ReloadedDatabase(
                    reference: reference,
                    rootGroup: rootGroup,
                    meta: KPMeta(
                        recycleBin: rootGroup.recycleBinUUID.map { .group($0) }
                    ),
                    formatVersion: .kdbx4(minor: 1),
                    sessionKey: SymmetricKey(size: .bits256),
                    openTimeSHA512: Data("injected-tree-hash".utf8),
                    binaryPool: BinaryPool(rawFields: [])
                )
            }
        )
        await vm.unlock(password: fixturePassword)
        try await vm.reloadDiscardingDraft()
        return vm
    }

    /// Unlocks the view model and waits for the unlock-triggered credential
    /// store populate to settle, so callers can install their own observers
    /// (including `XCTFail`-ing ones) without catching the initial refresh.
    private func unlockAwaitingInitialPopulate(_ viewModel: DatabaseViewModel) async {
        let initialPopulateExpectation = expectation(description: "Initial credential store populate after unlock")
        var didObserveInitialPopulate = false
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            guard didObserveInitialPopulate == false else { return }
            didObserveInitialPopulate = true
            initialPopulateExpectation.fulfill()
        }

        await viewModel.unlock(password: fixturePassword)

        await fulfillment(of: [initialPopulateExpectation], timeout: 30)
        CredentialIdentityStoreManager.populateObserver = nil
    }

    private func makeCleanDraft(from viewModel: DatabaseViewModel) throws -> DatabaseDraft {
        guard let rootGroup = viewModel.rootGroup else {
            throw TestError.missingRootGroup
        }
        guard let sessionKey = viewModel.sessionKey else {
            throw TestError.missingSessionKey
        }

        return DatabaseDraft(
            rootGroup: rootGroup,
            meta: KPMeta(
                recycleBin: rootGroup.recycleBinUUID.map { .group($0) }
            ),
            sessionKey: sessionKey
        )
    }

    private func makeDirtyDraft(
        from viewModel: DatabaseViewModel,
        entryTitle: String
    ) throws -> DatabaseDraft {
        let cleanDraft = try makeCleanDraft(from: viewModel)
        let parentGroupID = TestDatabaseSupport.visibleRootGroupID(in: cleanDraft.rootGroup)
        return try cleanDraft.apply(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(
                    title: entryTitle,
                    password: "secret-\(entryTitle)"
                )
            )
        )
    }

    /// A KDBX file that opens with the fixture password but whose content
    /// diverged, standing in for the copy another client wrote.
    ///
    /// Built with a throwaway session key: `KDBXWriter` re-encrypts protected
    /// values into the file's own inner stream, so the bytes it produces are
    /// independent of whatever key the reader later parses them under.
    private func makeRemoteVariantData(
        binaryPoolFields: [Data]? = nil,
        mutate: (KPGroup) -> Void
    ) throws -> Data {
        let compositeKey = try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil)
        let scratchSessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(
            data: try Data(contentsOf: fixtureURL()),
            compositeKey: compositeKey,
            sessionKey: scratchSessionKey,
            kdfPolicy: .mainApp
        )

        let visibleRoot = TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup) == parsed.rootGroup.id
            ? parsed.rootGroup
            : parsed.rootGroup.groups[0]
        mutate(visibleRoot)

        var header = parsed.header
        if let binaryPoolFields {
            header.innerHeaderBinaryFields = binaryPoolFields
        }

        return try KDBXWriter.write(
            rootGroup: parsed.rootGroup,
            meta: parsed.meta,
            compositeKey: compositeKey,
            header: header,
            sessionKey: scratchSessionKey,
            kdfPolicy: .mainApp
        )
    }

    private func allEntryTitles(in group: KPGroup) -> [String] {
        group.entries.map(\.title) + group.groups.flatMap(allEntryTitles(in:))
    }

    private var fixtureCopyDirectory: URL?

    /// A per-test copy, so a save never reaches the bundled fixture.
    private func fixtureURL() throws -> URL {
        if let fixtureCopyDirectory {
            return fixtureCopyDirectory.appendingPathComponent("test.kdbx")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent("test.kdbx")
        try FileManager.default.copyItem(
            at: TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: DatabaseViewModelTests.self)),
            to: copy
        )
        fixtureCopyDirectory = directory
        return copy
    }

    private func legacyFixtureURL() throws -> URL {
        try TestDatabaseSupport.fixtureURL(named: "legacy-kdbx31", bundle: Bundle(for: DatabaseViewModelTests.self))
    }

    private func passkeyFields() -> [String: String] {
        [
            PasskeyCredential.credentialIDKey: "dGVzdC1jcmVkZW50aWFsLWlk",
            PasskeyCredential.relyingPartyKey: "example.com",
            PasskeyCredential.usernameKey: "alice@example.com",
            PasskeyCredential.userHandleKey: "dXNlci1oYW5kbGU",
        ]
    }

    private func expectedConflictFilename(originalFilename: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        // Seconds, matching `DatabaseViewModel.conflictCopyFilename`: minute
        // granularity let two resolutions moments apart collide on one name.
        formatter.dateFormat = "yyyy-MM-dd HHmmss"

        let stem = (originalFilename as NSString).deletingPathExtension
        let ext = (originalFilename as NSString).pathExtension
        let suffix = " (conflict \(formatter.string(from: date)))"
        if ext.isEmpty {
            return stem + suffix
        }
        return "\(stem)\(suffix).\(ext)"
    }

    private func XCTAssertState(_ state: DatabaseViewModel.State, is expected: ExpectedState, file: StaticString = #filePath, line: UInt = #line) {
        switch (state, expected) {
        case (.locked, .locked), (.unlocking, .unlocking), (.unlocked, .unlocked):
            return
        case (.error, .error):
            return
        default:
            XCTFail("Unexpected state: \(state)", file: file, line: line)
        }
    }

    private enum ExpectedState {
        case locked
        case unlocking
        case unlocked
        case error
    }

    private enum TestError: Error {
        case missingRootGroup
        case missingSessionKey
    }
}

private actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isPaused = false

    func pause(started: XCTestExpectation) async {
        isPaused = true
        started.fulfill()
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func waitUntilPaused() async {
        while isPaused == false {
            await Task.yield()
        }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

/// Parks the first save-operation call until the test releases it, so an edit
/// can land while that save is provably in flight. Later calls pass through.
actor InFlightSaveGate {
    private var startWaiter: CheckedContinuation<Bool, Never>?
    private var hasStarted = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var isReleased = false

    func parkFirstCall() async {
        guard hasStarted == false else { return }
        hasStarted = true
        startWaiter?.resume(returning: true)
        startWaiter = nil
        guard isReleased == false else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    enum WaitFailure: Error { case operationDidNotEnter }

    func firstCallStarted<Value: Sendable, Failure: Error>(for operation: Task<Value, Failure>) async throws {
        guard !hasStarted else { return }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            startWaiter?.resume(returning: false)
            startWaiter = nil
        }
        let entered = await withCheckedContinuation { startWaiter = $0 }
        deadline.cancel()
        if !entered {
            releaseFirstCall()
            if case .failure(let failure) = await operation.result { throw failure }
            throw WaitFailure.operationDidNotEnter
        }
    }

    func releaseFirstCall() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class SavedDraftCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedDrafts: [DatabaseDraft] = []

    func record(_ draft: DatabaseDraft) {
        lock.lock()
        storedDrafts.append(draft)
        lock.unlock()
    }

    var drafts: [DatabaseDraft] {
        lock.lock()
        defer { lock.unlock() }
        return storedDrafts
    }
}

private actor SavedDraftRecorder {
    private(set) var editCounts: [Int] = []

    func record(editCount: Int) {
        editCounts.append(editCount)
    }
}

private final class RekeyedKeyCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedOldKey: SymmetricKey?
    private var storedNewKey: SymmetricKey?
    private var storedExpectedRev: String?
    private var writes = 0
    var writeCount: Int { lock.withLock { writes } }

    func record(oldKey: SymmetricKey?, newKey: SymmetricKey?, expectedRev: String? = nil) {
        lock.lock()
        writes += 1
        storedOldKey = oldKey
        storedNewKey = newKey
        storedExpectedRev = expectedRev
        lock.unlock()
    }

    var oldKey: SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        return storedOldKey
    }

    var newKey: SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        return storedNewKey
    }

    var expectedRev: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedExpectedRev
    }
}

private final class DraftPoolRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var pools: [[Data]?] = []

    var recorded: [[Data]?] {
        lock.lock()
        defer { lock.unlock() }
        return pools
    }

    func record(_ pool: [Data]?) {
        lock.lock()
        defer { lock.unlock() }
        pools.append(pool)
    }
}

/// Scripts a sequence of save outcomes and records what each save was gated
/// on, so a merge save's baseline can be asserted from the seam the view model
/// actually calls.
private final class MergeSaveRecorder: @unchecked Sendable {
    struct Call {
        let openTimeSHA512: Data
        let reconciledRemoteSHA512: Data?
        let expectedRev: String?
        let rootGroup: KPGroup
    }

    private let lock = NSLock()
    private var results: [SaveResult]
    private var calls: [Call] = []

    init(results: [SaveResult]) {
        self.results = results
    }

    var recordedCalls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func record(
        openTimeSHA512: Data,
        reconciledRemoteSHA512: Data?,
        expectedRev: String?,
        rootGroup: KPGroup
    ) -> SaveResult {
        lock.lock()
        defer { lock.unlock() }
        calls.append(
            Call(
                openTimeSHA512: openTimeSHA512,
                reconciledRemoteSHA512: reconciledRemoteSHA512,
                expectedRev: expectedRev,
                rootGroup: rootGroup
            )
        )
        // The last scripted outcome repeats, so an unexpected extra save is
        // visible in the call count rather than trapping.
        return results.count > 1 ? results.removeFirst() : results[0]
    }
}

private final class EncryptionSettingsCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCompositeKey: SymmetricKey?
    private var storedNewCompositeKey: SymmetricKey?
    private var storedChange: EncryptionSettingsChange?
    private var storedExpectedRev: String?

    func record(
        compositeKey: SymmetricKey,
        newCompositeKey: SymmetricKey?,
        change: EncryptionSettingsChange?,
        expectedRev: String? = nil
    ) {
        lock.lock()
        storedCompositeKey = compositeKey
        storedNewCompositeKey = newCompositeKey
        storedChange = change
        storedExpectedRev = expectedRev
        lock.unlock()
    }

    var compositeKey: SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        return storedCompositeKey
    }

    var newCompositeKey: SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        return storedNewCompositeKey
    }

    var change: EncryptionSettingsChange? {
        lock.lock()
        defer { lock.unlock() }
        return storedChange
    }

    var expectedRev: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedExpectedRev
    }
}

private final class CallTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0

    var didCall: Bool {
        lock.lock()
        defer { lock.unlock() }
        return callCount > 0
    }

    func recordCall() {
        lock.lock()
        callCount += 1
        lock.unlock()
    }
}

@MainActor
private final class LockPendingProbe {
    weak var viewModel: DatabaseViewModel?
    private(set) var observations: [Bool] = []

    func record() {
        observations.append(viewModel?.isLockPending ?? false)
    }
}

private actor ConflictCopyRecorder {
    private var calls: [(filename: String, bytes: Data, batchID: UUID?)] = []

    func record(filename: String, bytes: Data) {
        calls.append((filename, bytes, nil))
    }

    func firstCall() -> (filename: String, bytes: Data, batchID: UUID?)? {
        calls.first
    }

    func recordAndIsFirst(filename: String, bytes: Data, batchID: UUID? = nil) -> Bool {
        calls.append((filename, bytes, batchID))
        return calls.count == 1
    }

    func allCalls() -> [(filename: String, bytes: Data, batchID: UUID?)] { calls }
}

private final class MutableNowProvider: @unchecked Sendable {
    var now: Date

    init(now: Date) {
        self.now = now
    }

    func advance(by interval: TimeInterval) {
        now.addTimeInterval(interval)
    }
}

private final class ReviewPromptCounter {
    var count = 0
}

private actor SaveOutcomeSwitch {
    private var failNext = true

    func takeFailure() -> Bool {
        defer { failNext = false }
        return failNext
    }
}

private final class KeyPublicationPause: @unchecked Sendable {
    let entered = XCTestExpectation(description: "publication boundary entered")
    let finished = XCTestExpectation(description: "publication worker joined")
    private let proceed = DispatchSemaphore(value: 0)
    private let entry = OSAllocatedUnfairLock(initialState: Optional<ContinuousClock.Instant>.none)
    var elapsedSinceEntry: Duration { entry.withLock { $0?.duration(to: .now) ?? .zero } }
    func wait() throws {
        let first = entry.withLock { value in
            guard value == nil else { return false }
            value = .now
            return true
        }
        guard first else { return }
        entered.fulfill()
        guard proceed.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileReadUnknown) }
    }
    func resume() { proceed.signal() }
}

#if os(macOS)
private actor HeldQuickUnlockKeys {
    private var continuation: CheckedContinuation<QuickUnlockKeys, Error>?
    var isWaiting: Bool { continuation != nil }

    func keys() async throws -> QuickUnlockKeys {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func finish(with keys: QuickUnlockKeys) {
        continuation?.resume(returning: keys)
        continuation = nil
    }
}
#endif

/// Holds an injected operation until the test releases it, however the two race.
private actor OpenGate {
    private var isHeld = false
    private var isReleased = false
    private var waiter: CheckedContinuation<Void, Never>?

    func hold() async {
        isHeld = true
        guard isReleased == false else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func waitUntilHeld() async {
        while isHeld == false {
            await Task.yield()
        }
    }

    func release() {
        isReleased = true
        waiter?.resume()
        waiter = nil
    }
}

@MainActor
private final class MergeAdmissionProbe {
    weak var viewModel: DatabaseViewModel?
    private(set) var calls = 0

    func nextCall() -> Int { calls += 1; return calls }

    func refreshFlipsToRecovery() async -> Bool {
        await viewModel?.refreshLocalConflictRecovery()
        return viewModel?.saveConflict?.requiresLocalRecovery == true
    }
}
