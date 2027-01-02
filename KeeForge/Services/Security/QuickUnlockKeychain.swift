import CryptoKit
import Foundation
import LocalAuthentication

/// What quick unlock reads from, and an unlock writes back to, the Keychain.
/// `storedKey` is the composite key, or the pre-key for a hardware-key
/// database, which never has an `expressKey`.
struct QuickUnlockKeys: Sendable {
    let storedKey: SymmetricKey
    var expressKey: ExpressUnlockKey?
}

/// The quick-unlock rules the app and both AutoFill extensions share.
enum QuickUnlockKeychain {
    /// Reads with the context that released the quick-unlock item. A missing
    /// or unreadable express item only costs the KDF. The context is spent
    /// afterwards, so it cannot release either item again without a prompt.
    static func retrieve(for reference: DatabaseReference, context: LAContext) throws -> QuickUnlockKeys {
        defer { context.invalidate() }
        let storedKey = try retrieveStoredKey(for: reference, context: context)
        guard reference.hardwareKey == nil,
              let payload = try? KeychainService.retrieveExpressUnlockKey(for: reference.id, context: context) else {
            return QuickUnlockKeys(storedKey: storedKey)
        }
        return QuickUnlockKeys(storedKey: storedKey, expressKey: ExpressUnlockKey(serialized: payload))
    }

    static func retrieveStoredKey(for reference: DatabaseReference, context: LAContext) throws -> SymmetricKey {
        do {
            return try KeychainService.retrieveCompositeKey(for: reference.id, context: context)
        } catch {
            guard KeychainService.isItemNotFound(error),
                  let legacyFilename = reference.legacyKeychainFilename else {
                throw error
            }

            return try KeychainService.retrieveLegacyCompositeKey(forFilename: legacyFilename, context: context)
        }
    }

    /// Returns whether the quick-unlock item now holds `keys.storedKey`.
    /// `masterKeyEntered` restarts the password interval; a quick unlock only
    /// starts it for an item stored before the interval existed.
    @discardableResult
    static func persist(_ keys: QuickUnlockKeys, for reference: DatabaseReference, masterKeyEntered: Bool) -> Bool {
        let outcome = persistKeychainItems(keys, for: reference, masterKeyEntered: masterKeyEntered)
        if outcome != .notStored { DatabaseListStore.clearLegacyKeychainFilename(for: reference) }
        return outcome == .stored
    }

    enum PersistenceOutcome { case notStored, stored, expiredAfterStoring }

    @discardableResult
    static func persistKeychainItems(_ keys: QuickUnlockKeys, for reference: DatabaseReference, masterKeyEntered: Bool) -> PersistenceOutcome {
        guard keepsUnlockKey(for: reference.id) else {
            expireIfDue(reference)
            return .notStored
        }
        // Silently skip when nothing could satisfy the item's access control:
        // no enrolled biometrics (and, on the Mac, no authorized Apple Watch)
        // is the common Mac desktop case. Password unlock stays primary,
        // nothing is stored, no error is surfaced, and there are no retry
        // loops. An existing Mac item is still refreshed; see
        // `KeychainService.shouldStoreQuickUnlockKey`.
        guard KeychainService.shouldStoreQuickUnlockKey(
            for: reference.id,
            legacyFilename: reference.legacyKeychainFilename
        ) else { return .notStored }

        do {
            try KeychainService.storeCompositeKey(keys.storedKey, for: reference.id)

            if let legacyFilename = reference.legacyKeychainFilename {
                KeychainService.deleteLegacyCompositeKey(forFilename: legacyFilename)
            }
        } catch {
            return .notStored
        }

        recordMasterKeyEntry(for: reference.id, replacingExisting: masterKeyEntered)
        // Written after the quick-unlock key, whose store just removed the
        // previous express item.
        if reference.hardwareKey == nil, let expressKey = keys.expressKey {
            try? KeychainService.storeExpressUnlockKey(expressKey.serialized(), for: reference.id)
        }
        // The other process may have switched to Always, or this database to
        // password only, while these items were written. It saves the setting
        // before it deletes, so either its sweep sees these items or this read
        // sees the setting.
        guard keepsUnlockKey(for: reference.id) else {
            expireIfDue(reference)
            return .expiredAfterStoring
        }
        return .stored
    }

    /// Whether persisting after a quick unlock that the stored express key
    /// opened would leave both items and the interval as they are. The
    /// express key's binding proves the stored key opens this version. Not
    /// redundant while the items must expire, a legacy item still needs
    /// migrating, or the interval has no start date yet.
    static func isRewriteRedundant(
        afterExpressUnlockOf reference: DatabaseReference,
        in defaults: UserDefaults = AppGroupContainer.defaults
    ) -> Bool {
        guard reference.hardwareKey == nil, reference.legacyKeychainFilename == nil,
              keepsUnlockKey(for: reference.id, in: defaults) else { return false }
        return withMasterKeyEntries(for: reference.id, access: .read, in: defaults) {
            $0[reference.id.uuidString] is Date
        }
    }

    // MARK: - Password-only databases

    private static func passwordOnlyKey(for databaseID: UUID) -> String {
        "KeeForge.quickUnlockPasswordOnly.\(databaseID.uuidString)"
    }

    /// Whether the user turned quick unlock off for this one database. One
    /// key per database, so the app and the extension never overwrite each
    /// other's choices.
    static func isPasswordOnly(_ databaseID: UUID, in defaults: UserDefaults = AppGroupContainer.defaults) -> Bool {
        defaults.bool(forKey: passwordOnlyKey(for: databaseID))
    }

    /// Saved before the items are deleted; see `persistKeychainItems`.
    static func setPasswordOnly(_ isPasswordOnly: Bool, for reference: DatabaseReference) {
        guard isPasswordOnly else { return removePasswordOnly(for: reference.id) }
        AppGroupContainer.defaults.set(true, forKey: passwordOnlyKey(for: reference.id))
        expireIfDue(reference)
    }

    static func removePasswordOnly(for databaseID: UUID) {
        AppGroupContainer.defaults.removeObject(forKey: passwordOnlyKey(for: databaseID))
    }

    private static func keepsUnlockKey(for databaseID: UUID, in defaults: UserDefaults = AppGroupContainer.defaults) -> Bool {
        SettingsService.quickUnlockPasswordInterval != .always && isPasswordOnly(databaseID, in: defaults) == false
    }

    // MARK: - Password interval

    private static let masterKeyEntriesKey = "KeeForge.quickUnlockMasterKeyEntries"
    // Per-process leaf lock: preferences only, never Keychain, list or owner calls.
    private static let masterKeyEntriesLock = NSLock()

    struct MasterKeyEntryAccessObserver: Sendable {
        enum Access: Sendable, Equatable { case record, remove, read }
        var willAccess: @Sendable (UUID, Access) -> Void = { _, _ in }
        var didRead: @Sendable (UUID, Access) -> Void = { _, _ in }
        var didWrite: @Sendable (UUID, Access) -> Void = { _, _ in }
    }
    @TaskLocal static var masterKeyEntryAccessObserver = MasterKeyEntryAccessObserver()

    private static func withMasterKeyEntries<T>(
        for databaseID: UUID, access: MasterKeyEntryAccessObserver.Access, in defaults: UserDefaults,
        _ body: ([String: Any]) -> T
    ) -> T {
        let observer = masterKeyEntryAccessObserver
        observer.willAccess(databaseID, access)
        masterKeyEntriesLock.lock()
        defer { masterKeyEntriesLock.unlock() }
        let entries = defaults.dictionary(forKey: masterKeyEntriesKey) ?? [:]
        observer.didRead(databaseID, access)
        return body(entries)
    }

    static func recordMasterKeyEntry(
        for databaseID: UUID,
        replacingExisting: Bool = true,
        at date: Date = .now,
        in defaults: UserDefaults = AppGroupContainer.defaults
    ) {
        withMasterKeyEntries(for: databaseID, access: .record, in: defaults) { existing in
            var entries = existing
            guard replacingExisting || entries[databaseID.uuidString] == nil else { return }
            entries[databaseID.uuidString] = date
            defaults.set(entries, forKey: masterKeyEntriesKey)
            masterKeyEntryAccessObserver.didWrite(databaseID, .record)
        }
    }

    static func removeMasterKeyEntry(for databaseID: UUID, in defaults: UserDefaults = AppGroupContainer.defaults) {
        withMasterKeyEntries(for: databaseID, access: .remove, in: defaults) { existing in
            var entries = existing
            guard entries.removeValue(forKey: databaseID.uuidString) != nil else { return }
            defaults.set(entries, forKey: masterKeyEntriesKey)
            masterKeyEntryAccessObserver.didWrite(databaseID, .remove)
        }
    }

    /// A password-only database is always due. A clock set back past the
    /// interval counts as due too, so moving the date cannot keep quick unlock
    /// alive.
    static func isMasterKeyDue(
        for databaseID: UUID,
        interval: SettingsService.QuickUnlockPasswordInterval = SettingsService.quickUnlockPasswordInterval,
        now: Date = .now,
        in defaults: UserDefaults = AppGroupContainer.defaults
    ) -> Bool {
        if interval == .always || isPasswordOnly(databaseID, in: defaults) { return true }
        guard let duration = interval.duration else { return false }
        let enteredAt = withMasterKeyEntries(for: databaseID, access: .read, in: defaults) { $0[databaseID.uuidString] as? Date }
        guard let enteredAt else { return false }
        return abs(now.timeIntervalSince(enteredAt)) >= duration
    }

    /// Deletes both items once the master key is due, so a cached key does
    /// not outlive the interval on disk. Returns whether it did.
    @discardableResult
    static func expireIfDue(_ reference: DatabaseReference) -> Bool {
        guard isMasterKeyDue(for: reference.id) else { return false }
        KeychainService.deleteCompositeKey(for: reference.id)
        if let legacyFilename = reference.legacyKeychainFilename {
            KeychainService.deleteLegacyCompositeKey(forFilename: legacyFilename)
        }
        return true
    }

    /// After the interval was shortened or set to `.always`, so saved keys
    /// that are now due go at once rather than at their next use.
    static func expireDueKeys() {
        for reference in DatabaseListStore.databases {
            expireIfDue(reference)
        }
    }

    /// After a save, which rotated the KDF salt so the item no longer opens
    /// the file. It is replaced only while a quick-unlock item exists, which
    /// a user who turned quick unlock off mid-session no longer has.
    static func replaceExpressKey(with key: ExpressUnlockKey?, for reference: DatabaseReference) {
        KeychainService.deleteExpressUnlockKey(for: reference.id)
        guard let key,
              reference.hardwareKey == nil,
              KeychainService.hasStoredKey(for: reference.id) else { return }
        try? KeychainService.storeExpressUnlockKey(key.serialized(), for: reference.id)
    }
}
