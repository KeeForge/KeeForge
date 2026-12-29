import CryptoKit
import Foundation
import LocalAuthentication
import Security
import XCTest
@testable import KeeForge

/// `KeychainService` stores composite keys behind
/// `quickUnlockAccessControlFlags` (see `storeCompositeKey(_:account:)`), so
/// `SecItemAdd` never needs authentication, but `SecItemCopyMatching` for the
/// actual bytes does. A headless XCTest run has no way to satisfy a Face ID/Touch ID
/// prompt, so tests that retrieve a *stored* key pass an `LAContext` with
/// `interactionNotAllowed = true` and accept either a successful decrypt
/// (round trip) or an auth-required failure that is provably not
/// "item not found" — the meaningful invariant either way. Deleted/absent
/// items always resolve to `errSecItemNotFound` deterministically, since
/// there is nothing to decrypt and no authentication is ever attempted.
final class KeychainServiceTests: XCTestCase {
    private var databaseIDsToClean: [UUID] = []
    private var legacyFilenamesToClean: [String] = []

    override func tearDown() {
        for databaseID in databaseIDsToClean {
            KeychainService.deleteCompositeKey(for: databaseID)
        }
        for filename in legacyFilenamesToClean {
            KeychainService.deleteLegacyCompositeKey(forFilename: filename)
        }
        databaseIDsToClean = []
        legacyFilenamesToClean = []
        super.tearDown()
    }

    // MARK: - Quick-unlock policy

    func testQuickUnlockItemNeverAdmitsThePasscodeOrLoginPassword() {
        let flags = KeychainService.quickUnlockAccessControlFlags

        XCTAssertTrue(flags.contains(.biometryCurrentSet))
        XCTAssertFalse(flags.contains(.userPresence))
        XCTAssertFalse(flags.contains(.devicePasscode))
        XCTAssertFalse(flags.contains(.applicationPassword))
        #if os(macOS)
        XCTAssertEqual(flags, [.biometryCurrentSet, .or, .companion])
        #else
        XCTAssertEqual(flags, .biometryCurrentSet, "iPhone and iPad stay biometric-only")
        #endif
    }

    func testQuickUnlockPromptMatchesTheItemAccessControl() {
        #if os(macOS)
        XCTAssertEqual(BiometricService.quickUnlockPolicy, .deviceOwnerAuthenticationWithBiometricsOrCompanion)
        #else
        XCTAssertEqual(BiometricService.quickUnlockPolicy, .deviceOwnerAuthenticationWithBiometrics)
        XCTAssertFalse(BiometricService.isCompanionAvailable)
        #endif
    }

    /// The Mac item also admits Apple Watch, so a read must never let the
    /// Keychain raise its own prompt: biometric-only AutoFill would otherwise
    /// see a Watch sheet. An absent item keeps this free of any real prompt.
    func testRetrievalLetsOnlyTheCallersEvaluatedPolicyPrompt() {
        let context = LAContext()

        XCTAssertThrowsError(try KeychainService.retrieveCompositeKey(for: trackedDatabaseID(), context: context))

        #if os(macOS)
        XCTAssertTrue(context.interactionNotAllowed)
        #else
        XCTAssertFalse(context.interactionNotAllowed)
        #endif
    }

    /// The master key can change on another device, so on the Mac the next
    /// unlock refreshes an existing item even with Touch ID and the watch
    /// both out of reach. iPhone and iPad keep skipping, as before.
    func testUnlockRefreshesAnExistingItemOnlyOnTheMacWhileNoMechanismIsAvailable() throws {
        try XCTSkipIf(BiometricService.isQuickUnlockAvailable, "Needs a host where quick unlock cannot authenticate.")
        let databaseID = trackedDatabaseID()
        try requireStore(Data("old-key".utf8), for: databaseID)

        let shouldStore = KeychainService.shouldStoreQuickUnlockKey(for: databaseID, legacyFilename: nil)

        #if os(macOS)
        XCTAssertTrue(shouldStore)
        #else
        XCTAssertFalse(shouldStore)
        #endif
    }

    func testUnlockCreatesNoItemWhileNoMechanismIsAvailable() throws {
        try XCTSkipIf(BiometricService.isQuickUnlockAvailable, "Needs a host where quick unlock cannot authenticate.")

        XCTAssertFalse(KeychainService.shouldStoreQuickUnlockKey(for: trackedDatabaseID(), legacyFilename: nil))
    }

    // MARK: - isItemNotFound

    func testIsItemNotFoundIsTrueOnlyForRetrieveFailedItemNotFoundStatus() {
        XCTAssertTrue(KeychainService.isItemNotFound(KeychainService.KeychainError.retrieveFailed(errSecItemNotFound)))

        XCTAssertFalse(
            KeychainService.isItemNotFound(KeychainService.KeychainError.retrieveFailed(errSecAuthFailed)),
            "A real auth failure must not be reported as item-not-found"
        )
        XCTAssertFalse(
            KeychainService.isItemNotFound(KeychainService.KeychainError.retrieveFailed(errSecInteractionNotAllowed)),
            "A real interaction-required failure must not be reported as item-not-found"
        )
        XCTAssertFalse(
            KeychainService.isItemNotFound(KeychainService.KeychainError.storeFailed(errSecItemNotFound)),
            "Only .retrieveFailed carries item-not-found semantics, not .storeFailed"
        )
        XCTAssertFalse(
            KeychainService.isItemNotFound(KeychainService.KeychainError.accessControlFailed),
            ".accessControlFailed is never item-not-found"
        )
        XCTAssertFalse(
            KeychainService.isItemNotFound(CocoaError(.fileNoSuchFile)),
            "Errors that are not a KeychainError must never be misreported as item-not-found"
        )
    }

    // MARK: - Store / delete / hasStoredKey (no biometric interaction required)

    func testStoreCompositeKeyOverwritesExistingItemWithoutDuplicateItemError() throws {
        let databaseID = trackedDatabaseID()

        try requireStore(Data("first-key".utf8), for: databaseID)
        // storeCompositeKey deletes any existing item before adding the new
        // one, so a second store for the same account must not throw
        // errSecDuplicateItem the way a bare SecItemAdd would.
        XCTAssertNoThrow(try KeychainService.storeCompositeKey(SymmetricKey(data: Data("second-key".utf8)), for: databaseID))
        XCTAssertTrue(KeychainService.hasStoredKey(for: databaseID))
    }

    func testHasStoredKeyReflectsStoreAndDeleteForADatabaseID() throws {
        let databaseID = trackedDatabaseID()

        XCTAssertFalse(KeychainService.hasStoredKey(for: databaseID))

        try requireStore(Data("some-composite-key".utf8), for: databaseID)
        XCTAssertTrue(KeychainService.hasStoredKey(for: databaseID))

        KeychainService.deleteCompositeKey(for: databaseID)
        XCTAssertFalse(KeychainService.hasStoredKey(for: databaseID))
    }

    func testDeleteCompositeKeyThenRetrieveThrowsItemNotFound() throws {
        let databaseID = trackedDatabaseID()
        try requireStore(Data("to-delete".utf8), for: databaseID)

        KeychainService.deleteCompositeKey(for: databaseID)

        let context = LAContext()
        context.interactionNotAllowed = true
        XCTAssertThrowsError(try KeychainService.retrieveCompositeKey(for: databaseID, context: context)) { error in
            XCTAssertTrue(KeychainService.isItemNotFound(error))
        }
    }

    func testRetrieveCompositeKeyForNeverStoredDatabaseIDThrowsItemNotFound() {
        let context = LAContext()
        context.interactionNotAllowed = true
        XCTAssertThrowsError(try KeychainService.retrieveCompositeKey(for: UUID(), context: context)) { error in
            XCTAssertTrue(KeychainService.isItemNotFound(error))
        }
    }

    // MARK: - Express-unlock item

    /// The express item was derived from the quick-unlock key, so replacing
    /// or removing that key (including from the AutoFill extension) drops it.
    func testReplacingTheQuickUnlockKeyDropsTheExpressItem() throws {
        let databaseID = trackedDatabaseID()
        try requireStore(Data("composite".utf8), for: databaseID)
        try KeychainService.storeExpressUnlockKey(Self.expressPayload, for: databaseID)
        XCTAssertTrue(KeychainService.hasExpressUnlockKey(for: databaseID))

        try KeychainService.storeCompositeKey(SymmetricKey(data: Data("new composite".utf8)), for: databaseID)

        XCTAssertFalse(KeychainService.hasExpressUnlockKey(for: databaseID))
        XCTAssertTrue(KeychainService.hasStoredKey(for: databaseID))
    }

    func testDeletingTheQuickUnlockKeyDropsTheExpressItem() throws {
        let databaseID = trackedDatabaseID()
        try requireStore(Data("composite".utf8), for: databaseID)
        try KeychainService.storeExpressUnlockKey(Self.expressPayload, for: databaseID)

        KeychainService.deleteCompositeKey(for: databaseID)

        XCTAssertFalse(KeychainService.hasExpressUnlockKey(for: databaseID))
        let context = LAContext()
        XCTAssertThrowsError(try KeychainService.retrieveExpressUnlockKey(for: databaseID, context: context)) { error in
            XCTAssertTrue(KeychainService.isItemNotFound(error))
        }
    }

    func testRemovingTheDatabaseOrTogglingItsHardwareKeyDropsTheExpressItem() throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        // Inside the container: the sandboxed Mac host cannot bookmark the bundle's fixture.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("express.kdbx", isDirectory: false)
        try Data("fixture".utf8).write(to: url)
        let reference = try DatabaseListStore.add(url: url)
        databaseIDsToClean.append(reference.id)

        try requireStore(Data("composite".utf8), for: reference.id)
        try KeychainService.storeExpressUnlockKey(Self.expressPayload, for: reference.id)
        DatabaseListStore.setHardwareKey(HardwareKeyConfiguration(transport: .nfc, slot: .two), for: reference)
        XCTAssertFalse(KeychainService.hasExpressUnlockKey(for: reference.id), "Adding a YubiKey changes what the keys mean")

        try requireStore(Data("composite".utf8), for: reference.id)
        try KeychainService.storeExpressUnlockKey(Self.expressPayload, for: reference.id)
        DatabaseListStore.remove(id: reference.id)
        XCTAssertFalse(KeychainService.hasExpressUnlockKey(for: reference.id))
    }

    /// Same protection as the quick-unlock item: this device only, only while
    /// unlocked, behind the biometric access control.
    func testExpressItemCarriesTheQuickUnlockProtection() throws {
        let databaseID = trackedDatabaseID()
        try requireStore(Data("composite".utf8), for: databaseID)
        try KeychainService.storeExpressUnlockKey(Self.expressPayload, for: databaseID)

        for account in ["compositeKey:\(databaseID.uuidString)", "expressUnlockKey:\(databaseID.uuidString)"] {
            let context = LAContext()
            context.interactionNotAllowed = true
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.keevault.app",
                kSecAttrAccount as String: account,
                kSecReturnAttributes as String: true,
                kSecUseAuthenticationContext as String: context,
                kSecUseDataProtectionKeychain as String: true,
            ]
            var result: AnyObject?
            XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess, account)
            let attributes = try XCTUnwrap(result as? [String: Any], account)
            XCTAssertEqual(
                attributes[kSecAttrAccessible as String] as? String,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
                account
            )
            XCTAssertNotNil(attributes[kSecAttrAccessControl as String], account)
            XCTAssertNotEqual(attributes[kSecAttrSynchronizable as String] as? Bool, true, account)
        }
    }

    private static let expressPayload = ExpressUnlockKey(
        binding: Data(repeating: 5, count: 32),
        transformedKey: SymmetricKey(size: .bits256)
    ).serialized()

    // MARK: - Store then retrieve (biometric-gated; environment-dependent)

    func testStoreThenRetrieveRoundTripsWhenNonInteractiveAuthSucceedsOrElseFailsWithAnAuthError() throws {
        let databaseID = trackedDatabaseID()
        let keyData = Data("composite-key-bytes".utf8)
        try requireStore(keyData, for: databaseID)

        let context = LAContext()
        context.interactionNotAllowed = true

        do {
            let retrieved = try KeychainService.retrieveCompositeKey(for: databaseID, context: context)
            XCTAssertEqual(retrieved, SymmetricKey(data: keyData), "A successful retrieve must return exactly the stored bytes")
        } catch {
            guard case KeychainService.KeychainError.retrieveFailed(let status) = error else {
                return XCTFail("Expected a Keychain authentication error, got \(error)")
            }
            XCTAssertTrue(
                status == errSecAuthFailed || status == errSecInteractionNotAllowed,
                "A stored key must return its bytes or require authentication; got status \(status)"
            )
        }
    }

    // MARK: - Legacy filename-keyed accounts (pre-migration compatibility)

    // KeychainService has no public writer for the legacy account, so these
    // tests seed it directly with the same service/account-key shape the
    // service uses internally, minus the biometric access control — which
    // keeps retrieval deterministic here.
    private static let legacyKeychainService = "com.keevault.app"

    private func legacyAccountKey(forFilename filename: String) -> String {
        "compositeKey:\(filename)"
    }

    private func seedLegacyItem(_ data: Data, forFilename filename: String) throws {
        let account = legacyAccountKey(forFilename: filename)
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.legacyKeychainService,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.legacyKeychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecUseDataProtectionKeychain as String: true,
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw XCTSkip("Keychain writes are unavailable in the current test host (status \(status)).")
        }
    }

    func testHasLegacyStoredKeyAndRetrieveLegacyCompositeKeyRoundTrip() throws {
        let filename = trackedLegacyFilename()
        let keyData = Data("legacy-composite-key".utf8)

        XCTAssertFalse(KeychainService.hasLegacyStoredKey(forFilename: filename))

        try seedLegacyItem(keyData, forFilename: filename)

        XCTAssertTrue(KeychainService.hasLegacyStoredKey(forFilename: filename))
        let context = LAContext()
        context.interactionNotAllowed = true
        let retrieved = try KeychainService.retrieveLegacyCompositeKey(forFilename: filename, context: context)
        XCTAssertEqual(retrieved, SymmetricKey(data: keyData))
    }

    func testDeleteLegacyCompositeKeyRemovesTheLegacyItemOnly() throws {
        let filename = trackedLegacyFilename()
        try seedLegacyItem(Data("legacy-to-delete".utf8), forFilename: filename)
        XCTAssertTrue(KeychainService.hasLegacyStoredKey(forFilename: filename))

        KeychainService.deleteLegacyCompositeKey(forFilename: filename)

        XCTAssertFalse(KeychainService.hasLegacyStoredKey(forFilename: filename))
        let context = LAContext()
        context.interactionNotAllowed = true
        XCTAssertThrowsError(
            try KeychainService.retrieveLegacyCompositeKey(forFilename: filename, context: context)
        ) { error in
            XCTAssertTrue(KeychainService.isItemNotFound(error))
        }
    }

    func testHasStoredKeyFallsBackToLegacyFilenameOnlyWhenThePrimaryAccountIsEmpty() throws {
        let databaseID = trackedDatabaseID()
        let filename = trackedLegacyFilename()

        // Neither the primary (UUID) nor legacy (filename) account has
        // anything stored yet.
        XCTAssertFalse(KeychainService.hasStoredKey(for: databaseID, legacyFilename: filename))

        // Only the legacy account has a key: the fallback must find it.
        try seedLegacyItem(Data("legacy-fallback".utf8), forFilename: filename)
        XCTAssertTrue(KeychainService.hasStoredKey(for: databaseID, legacyFilename: filename))

        // Once the primary (migrated) account also has a key, the combined
        // check still reports true (primary alone is sufficient).
        try requireStore(Data("migrated-key".utf8), for: databaseID)
        KeychainService.deleteLegacyCompositeKey(forFilename: filename)
        XCTAssertTrue(
            KeychainService.hasStoredKey(for: databaseID, legacyFilename: filename),
            "Once migrated, the primary account alone must satisfy the combined check"
        )
    }

    func testHasStoredKeyWithoutLegacyFilenameIgnoresAnyLegacyItem() throws {
        let databaseID = trackedDatabaseID()
        let filename = trackedLegacyFilename()
        try seedLegacyItem(Data("legacy-only".utf8), forFilename: filename)

        XCTAssertFalse(
            KeychainService.hasStoredKey(for: databaseID, legacyFilename: nil),
            "Without a legacyFilename to fall back to, an unrelated legacy item must not count"
        )
    }

    // MARK: - AutoFill key-file access

    func testAutoFillKeyFileAccessStaysOnThisDeviceAndIsReadableOnlyWhileUnlocked() {
        let item = KeychainService.autoFillKeyFileAccessItem(Data())

        XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(item[kSecUseDataProtectionKeychain as String] as? Bool, true,
                       "The file-based Mac keychain has no access groups")
        XCTAssertNil(item[kSecAttrSynchronizable as String])
        XCTAssertNil(item[kSecAttrAccessGroup as String], "It must land in the first group, the one shared with AutoFill")
    }

    func testAutoFillKeyFileAccessRoundTripReplaceAndDelete() throws {
        let account = "test-\(UUID().uuidString)"
        defer { try? KeychainService.replaceAutoFillKeyFileAccess(nil, account: account) }
        XCTAssertNil(KeychainService.autoFillKeyFileAccess(account: account))
        do {
            try KeychainService.replaceAutoFillKeyFileAccess(Data("first".utf8), account: account)
        } catch {
            throw XCTSkip("Keychain writes are unavailable in the current test host: \(error)")
        }
        XCTAssertEqual(KeychainService.autoFillKeyFileAccess(account: account), Data("first".utf8))

        try KeychainService.replaceAutoFillKeyFileAccess(Data("second".utf8), account: account)
        XCTAssertEqual(KeychainService.autoFillKeyFileAccess(account: account), Data("second".utf8))

        try KeychainService.replaceAutoFillKeyFileAccess(nil, account: account)
        XCTAssertNil(KeychainService.autoFillKeyFileAccess(account: account))
    }

    // MARK: - Helpers

    private func trackedDatabaseID() -> UUID {
        let id = UUID()
        databaseIDsToClean.append(id)
        return id
    }

    private func trackedLegacyFilename() -> String {
        let filename = "legacy-\(UUID().uuidString).kdbx"
        legacyFilenamesToClean.append(filename)
        return filename
    }

    private func requireStore(_ key: Data, for databaseID: UUID) throws {
        do {
            try KeychainService.storeCompositeKey(SymmetricKey(data: key), for: databaseID)
        } catch {
            throw XCTSkip("Keychain writes are unavailable in the current test host: \(error)")
        }
    }
}
