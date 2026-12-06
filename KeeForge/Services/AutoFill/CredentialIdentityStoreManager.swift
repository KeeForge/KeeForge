@preconcurrency import AuthenticationServices
import CryptoKit
import Foundation
import OSLog
import SiteMatching

// MARK: - Record identifier

/// The record identifier KeeForge attaches to every credential identity it
/// publishes to the system credential identity store — password, passkey, and
/// one-time-code identities alike. This type is the ONLY place the identifier
/// format is encoded or parsed; every call site (publication, targeted
/// removal, and the extension's entry lookup) goes through it.
///
/// Wire format (current, version `v2`):
///
///     v2:<database-uuid>:<entry-uuid>
///
/// A colon-joined, version-prefixed compact string (KeePassium-style, not
/// JSON) where `<database-uuid>` is the owning `DatabaseReference.id` and
/// `<entry-uuid>` is the KeePass entry's UUID, both in `UUID.uuidString`
/// form. A colon can never appear inside a UUID string, so the join is
/// unambiguous. Parsing classifies three shapes:
///
/// - `.current` — the tagged `v2:` format above.
/// - `.legacy` — a bare entry UUID, published by pre-feature builds
///   (implicitly "v1"). It means "entry in the active AutoFill database" and
///   keeps pre-update QuickType suggestions filling until the next full-store
///   refresh replaces them with tagged identities.
/// - `.unrecognized` — anything else (garbage, unknown version prefix,
///   truncated or malformed fields); treated as stale, so callers fall back
///   to their existing not-found / interactive paths.
struct CredentialRecordIdentifier: Hashable, Sendable {
    /// `DatabaseReference.id` of the database that owns the entry.
    let databaseID: UUID
    /// UUID of the KeePass entry inside that database.
    let entryID: UUID

    private static let versionPrefix = "v2"
    private static let separator: Character = ":"

    /// The string stored in `ASCredentialIdentity.recordIdentifier`.
    var encoded: String {
        "\(Self.versionPrefix)\(Self.separator)\(databaseID.uuidString)\(Self.separator)\(entryID.uuidString)"
    }

    /// Classification of a record identifier read back from the system store.
    enum ParseResult: Hashable, Sendable {
        case current(CredentialRecordIdentifier)
        case legacy(entryID: UUID)
        case unrecognized

        /// The entry UUID for both resolvable formats; `nil` for stale strings.
        var entryID: UUID? {
            switch self {
            case .current(let identifier): identifier.entryID
            case .legacy(let entryID): entryID
            case .unrecognized: nil
            }
        }

        /// The owning database for the current format only. Legacy
        /// identifiers carry no attribution — whether they belong to a given
        /// database (via the active pointer) is the caller's decision.
        var databaseID: UUID? {
            switch self {
            case .current(let identifier): identifier.databaseID
            case .legacy, .unrecognized: nil
            }
        }
    }

    static func parse(_ rawValue: String) -> ParseResult {
        if let bareEntryID = UUID(uuidString: rawValue) {
            return .legacy(entryID: bareEntryID)
        }

        let parts = rawValue.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == 3,
              String(parts[0]) == versionPrefix,
              let databaseID = UUID(uuidString: String(parts[1])),
              let entryID = UUID(uuidString: String(parts[2]))
        else {
            return .unrecognized
        }

        return .current(CredentialRecordIdentifier(databaseID: databaseID, entryID: entryID))
    }
}

// MARK: - Store seam

/// The two `ASCredentialIdentityStoreState` flags every mutation depends on.
///
/// `supportsIncrementalUpdates` was false for a real enabled provider on
/// macOS 26.5; macOS 27.0.1 reports true. Apple defines
/// `saveCredentialIdentities` as "pass all credential identities" and
/// `removeCredentialIdentities` as unsupported where it is false, so additive
/// saves and targeted removals only ever happen where the flag is true.
struct CredentialIdentityStoreCapabilities: Sendable {
    let isEnabled: Bool
    let supportsIncrementalUpdates: Bool
}

/// Abstraction over the `ASCredentialIdentityStore` operations
/// `CredentialIdentityStoreManager` uses, so unit tests can drive the
/// populate / enumerate / filter / remove logic against an in-memory fake
/// (an `actor` conformance satisfies the async requirements naturally).
/// Production uses `SystemCredentialIdentityStore`, and tests swap the store
/// via `CredentialIdentityStoreManager.storeProviderOverride`.
protocol CredentialIdentityStoreProviding: Sendable {
    /// One snapshot of `ASCredentialIdentityStore.state()`, so a mutation
    /// reads both flags it depends on in a single system call.
    func capabilities() async -> CredentialIdentityStoreCapabilities
    func replaceCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws
    func saveCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws
    func removeCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws
    func removeAllCredentialIdentities() async throws
    /// Every identity this app has published. Throws when the system returns
    /// objects whose ownership cannot be read (iOS and macOS 27.0.1 return
    /// only such objects), so callers never see an unreadable store as empty.
    /// Simulator runtimes (verified iOS 18.5 and 26.5) return an empty array
    /// despite persisted writes, so enumeration-dependent flows can only be
    /// exercised on a physical device.
    func credentialIdentities() async throws -> [any ASCredentialIdentity]
}

enum CredentialIdentityStoreReadError: Error, Equatable, CustomStringConvertible {
    case nonConformingIdentities(count: Int)

    var description: String {
        switch self {
        case .nonConformingIdentities(let count):
            "System credential store returned \(count) identities without ASCredentialIdentity conformance; their database ownership cannot be read."
        }
    }
}

/// Production conformance wrapping `ASCredentialIdentityStore.shared`.
struct SystemCredentialIdentityStore: CredentialIdentityStoreProviding {
    /// NSArray avoids Swift's deferred bridge trap on malformed OS results.
    static func validatedIdentities(
        _ identities: [any ASCredentialIdentity]
    ) throws -> [any ASCredentialIdentity] {
        let objects = identities as NSArray
        let validated = objects.compactMap { $0 as? any ASCredentialIdentity }
        guard validated.count == objects.count else {
            throw CredentialIdentityStoreReadError.nonConformingIdentities(count: objects.count - validated.count)
        }
        return validated
    }

    func capabilities() async -> CredentialIdentityStoreCapabilities {
        let state = await ASCredentialIdentityStore.shared.state()
        return CredentialIdentityStoreCapabilities(
            isEnabled: state.isEnabled,
            supportsIncrementalUpdates: state.supportsIncrementalUpdates
        )
    }

    func replaceCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws {
        try await ASCredentialIdentityStore.shared.replaceCredentialIdentities(identities)
    }

    func saveCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws {
        try await ASCredentialIdentityStore.shared.saveCredentialIdentities(identities)
    }

    func removeCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws {
        try await ASCredentialIdentityStore.shared.removeCredentialIdentities(identities)
    }

    func removeAllCredentialIdentities() async throws {
        try await ASCredentialIdentityStore.shared.removeAllCredentialIdentities()
    }

    func credentialIdentities() async throws -> [any ASCredentialIdentity] {
        try Self.validatedIdentities(
            await ASCredentialIdentityStore.shared.credentialIdentities(forService: nil))
    }
}

// MARK: - Manager

#if DEBUG
private final class CredentialIdentityStoreOverrideStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (any CredentialIdentityStoreProviding)?
    private var populateObserver: ((UUID, [KPEntry]) -> Void)?
    private var clearObserver: (() -> Void)?
    private var removeDatabaseObserver: ((UUID, Bool) -> Void)?
    private var removeIdentityObserver: ((String) -> Void)?

    func get() -> (any CredentialIdentityStoreProviding)? {
        lock.withLock { value }
    }

    func set(_ value: (any CredentialIdentityStoreProviding)?) {
        lock.withLock { self.value = value }
    }

    func getPopulateObserver() -> ((UUID, [KPEntry]) -> Void)? {
        lock.withLock { populateObserver }
    }

    func setPopulateObserver(_ observer: ((UUID, [KPEntry]) -> Void)?) {
        lock.withLock { populateObserver = observer }
    }

    func getClearObserver() -> (() -> Void)? {
        lock.withLock { clearObserver }
    }

    func setClearObserver(_ observer: (() -> Void)?) {
        lock.withLock { clearObserver = observer }
    }

    func getRemoveDatabaseObserver() -> ((UUID, Bool) -> Void)? {
        lock.withLock { removeDatabaseObserver }
    }

    func setRemoveDatabaseObserver(_ observer: ((UUID, Bool) -> Void)?) {
        lock.withLock { removeDatabaseObserver = observer }
    }

    func getRemoveIdentityObserver() -> ((String) -> Void)? {
        lock.withLock { removeIdentityObserver }
    }

    func setRemoveIdentityObserver(_ observer: ((String) -> Void)?) {
        lock.withLock { removeIdentityObserver = observer }
    }
}

private final class CredentialIdentityStorePopulateCallback: @unchecked Sendable {
    private let body: @MainActor ([KPEntry]) -> Void

    init(body: @escaping @MainActor ([KPEntry]) -> Void) {
        self.body = body
    }

    @MainActor
    func invoke(_ entries: [KPEntry]) {
        body(entries)
    }
}

private final class CredentialIdentityStoreObserverCallback: @unchecked Sendable {
    private let body: @MainActor () -> Void

    init(body: @escaping @MainActor () -> Void) {
        self.body = body
    }

    @MainActor
    func invoke() {
        body()
    }
}
#endif

/// ASCredentialIdentityStore has no documented transaction boundary around
/// enumerate-then-mutate sequences. A single worker keeps every mutation,
/// including its enumeration snapshot, off the main actor and in invocation
/// order without holding a lock across an async system call.
private final class CredentialIdentityStoreMutationQueue: @unchecked Sendable {
    private typealias Operation = @Sendable () async -> Void
    private let lock = NSLock()
    private var pending: [Operation] = []
    private var isDraining = false

    /// Synchronously admits work so call order is established before any
    /// asynchronous execution can begin. One worker drains the queue instead
    /// of retaining a task chain for every pending operation.
    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let shouldStartWorker = lock.withLock {
            pending.append(operation)
            guard !isDraining else { return false }
            isDraining = true
            return true
        }

        if shouldStartWorker {
            Task.detached { [self] in
                await drain()
            }
        }
    }

    private func drain() async {
        while let operation = lock.withLock({ () -> Operation? in
            guard !pending.isEmpty else {
                isDraining = false
                return nil
            }
            return pending.removeFirst()
        }) {
            await operation()
        }
    }

    func waitUntilDrained() async {
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock {
                guard isDraining else { return true }
                pending.append {
                    continuation.resume()
                }
                return false
            }

            if resumeImmediately {
                continuation.resume()
            }
        }
    }
}

/// What this process last wrote to the credential identity store, so an
/// in-session refresh that would publish the same identity set again can be
/// skipped.
///
/// Every mutation, in either process, stamps a fresh token into the App Group
/// defaults after its store call. A recorded publication is trusted only while
/// that token is still the one it wrote: any later write by this process, the
/// AutoFill extension, a removal or a clear makes it stale. Changes the system
/// makes on its own (the user switching AutoFill providers) leave no token,
/// which is why unlocks and explicit refreshes never skip.
private final class CredentialIdentityPublicationLedger: @unchecked Sendable {
    struct Publication: Equatable {
        let databaseID: UUID
        let digest: Data
        let token: String
    }

    static let tokenKey = "credentialIdentityStoreMutationToken"

    private let lock = NSLock()
    private var last: Publication?

    /// Called only from the mutation queue.
    func isCurrent(databaseID: UUID, digest: Data) -> Bool {
        guard let recorded = lock.withLock({ last }),
              recorded.databaseID == databaseID, recorded.digest == digest else { return false }
        return AppGroupContainer.defaults.string(forKey: Self.tokenKey) == recorded.token
    }

    /// Called after a successful publication of exactly `digest`.
    func recordPublication(databaseID: UUID, digest: Data) {
        let token = Self.stampToken()
        lock.withLock { last = Publication(databaseID: databaseID, digest: digest, token: token) }
    }

    /// Called after any other write, a failed write, or a disabled store.
    func recordStoreChanged() {
        lock.withLock { last = nil }
        _ = Self.stampToken()
    }

    func forget() {
        lock.withLock { last = nil }
    }

    private static func stampToken() -> String {
        let token = UUID().uuidString
        AppGroupContainer.defaults.set(token, forKey: tokenKey)
        return token
    }
}

enum CredentialIdentityStoreManager: Sendable {
    private static let logger = Logger(subsystem: "KeeForge", category: "CredentialIdentityStore")
    private static let mutationQueue = CredentialIdentityStoreMutationQueue()
    private static let publicationLedger = CredentialIdentityPublicationLedger()

    #if DEBUG
    private static let storeProviderOverrideStorage = CredentialIdentityStoreOverrideStorage()
    private static let observerCallbackQueue = CredentialIdentityStoreMutationQueue()
    #endif

    #if DEBUG
    /// Test hooks, fired on the main actor when the corresponding operation
    /// is invoked (fire-and-forget, before the async store work completes).
    /// `populateObserver` receives the owning database id and the eligible
    /// (non-expired) entries per refresh; `removeDatabaseObserver` receives
    /// the database id passed to targeted removal together with the
    /// `includingLegacyIdentifiers` flag it was invoked with.
    @MainActor static var populateObserver: ((UUID, [KPEntry]) -> Void)? {
        get { storeProviderOverrideStorage.getPopulateObserver() }
        set { storeProviderOverrideStorage.setPopulateObserver(newValue) }
    }
    @MainActor static var clearObserver: (() -> Void)? {
        get { storeProviderOverrideStorage.getClearObserver() }
        set { storeProviderOverrideStorage.setClearObserver(newValue) }
    }
    @MainActor static var removeDatabaseObserver: ((UUID, Bool) -> Void)? {
        get { storeProviderOverrideStorage.getRemoveDatabaseObserver() }
        set { storeProviderOverrideStorage.setRemoveDatabaseObserver(newValue) }
    }
    /// Fires with the exact record-identifier string passed to
    /// `removeIdentity(withRecordIdentifier:)`.
    @MainActor static var removeIdentityObserver: ((String) -> Void)? {
        get { storeProviderOverrideStorage.getRemoveIdentityObserver() }
        set { storeProviderOverrideStorage.setRemoveIdentityObserver(newValue) }
    }
    /// Test seam: when non-nil, every operation runs against this store
    /// instead of the system one. Reset to nil in setUp/tearDown.
    @MainActor static var storeProviderOverride: (any CredentialIdentityStoreProviding)? {
        get { storeProviderOverrideStorage.get() }
        set {
            storeProviderOverrideStorage.set(newValue)
            // A different store holds none of what an earlier one was given.
            publicationLedger.forget()
        }
    }
    #endif

    private static func currentStore() -> any CredentialIdentityStoreProviding {
        #if DEBUG
        // Capture the lock-backed seam synchronously before enqueueing work.
        if let override = storeProviderOverrideStorage.get() {
            return override
        }
        #endif
        return SystemCredentialIdentityStore()
    }
    /// Unless `stampsStoreChange` is false (populate records its own
    /// outcome), the operation invalidates every recorded publication once it
    /// has run, whatever it did to the store.
    private static func enqueueMutation(
        stampsStoreChange: Bool = true,
        _ operation: @escaping @Sendable (any CredentialIdentityStoreProviding) async -> Void
    ) {
        #if DEBUG
        // A unit-test host is the real signed app; without a fake installed a
        // mutation would land in the developer's own system store.
        if AppGroupContainer.isRedirectedForTesting, storeProviderOverrideStorage.get() == nil {
            return
        }
        #endif
        let store = currentStore()
        mutationQueue.enqueue {
            await operation(store)
            if stampsStoreChange { publicationLedger.recordStoreChanged() }
        }
    }

    #if DEBUG
    /// Test-only barrier for the process-wide mutation queue.
    static func waitForPendingMutations() async {
        await mutationQueue.waitUntilDrained()
        await observerCallbackQueue.waitUntilDrained()
    }
    #endif

    /// Publishes `entries` as the credential identities of the database with
    /// id `databaseID` (the owning `DatabaseReference.id`).
    ///
    /// Where the store supports incremental updates (iOS) this is a
    /// **per-database refresh**, not a whole-store replace: other enabled
    /// databases' identities survive, so QuickType aggregates suggestions
    /// across every enabled database.
    ///
    /// That aggregation needs incremental updates. Where macOS reports none
    /// every refresh is a whole-store replace and the store holds the most
    /// recently unlocked database alone.
    /// The reasoning and the user-visible consequence are in
    /// `../../../AutoFillExtension/AGENTS.md`.
    ///
    /// Refresh decision tree (incremental stores only):
    /// 1. Enumerate the store. If it cannot be read, follow
    ///    `refreshWithoutEnumeration` instead of the steps below.
    /// 2. If enumeration shows no other database's identities (a `.current`
    ///    tag owned by a different database) and no identity
    ///    lacks a readable runtime `recordIdentifier`, do an atomic whole-store
    ///    `replaceCredentialIdentities` exactly as before aggregation
    ///    (`removeAllCredentialIdentities` when this database has no eligible
    ///    identities). With no other publishers this is equivalent to a
    ///    per-database refresh, and the full replace also purges legacy
    ///    (bare-UUID) and unrecognized identifiers.
    /// 3. If enumeration contains an identity without a readable runtime
    ///    `recordIdentifier`, use the conservative additive path so that
    ///    unknown system identities are never deleted by this refresh.
    /// 4. Otherwise remove the identities this database owns **plus** every
    ///    legacy-format identity (pre-tagging publications, only ever made by
    ///    the then-active database and superseded by this refresh), then
    ///    additively `saveCredentialIdentities` the current set. When the
    ///    current set is empty only the removal happens — other databases'
    ///    identities are kept, never wiped.
    ///
    /// Because each refresh first drops the database's own stale identities,
    /// a deleted entry can never linger past its database's next refresh; no
    /// Strongbox-style periodic full clear is needed.
    ///
    /// The queue serializes calls within this process only. The main app and
    /// extension are separate processes and can still mutate the system store
    /// concurrently (unlock vs. in-extension save); enumerate-then-mutate is
    /// not atomic across that boundary. Worst case is a briefly stale or
    /// duplicate suggestion, corrected by the affected database's next
    /// refresh; no IPC or cross-process lock is layered on top.
    ///
    /// With `onlyWhileActiveWithoutIncrementalUpdates` (a locked session
    /// putting back its saved tree after dropping a published draft) a store
    /// without incremental updates is written only while the active AutoFill
    /// pointer still names `databaseID`, so a database that does not own that
    /// store never takes it over; an incremental store refreshes this
    /// database's identities as usual. Neither path moves the pointer.
    static func populate(
        with entries: [KPEntry],
        for databaseID: UUID,
        onlyWhileActiveWithoutIncrementalUpdates: Bool = false
    ) {
        let eligibleEntries = entries.filter { !$0.isExpired() }
        #if DEBUG
        notifyPopulateObserver(databaseID: databaseID) { eligibleEntries }
        #endif
        enqueuePopulate(
            for: databaseID,
            onlyWhileActiveWithoutIncrementalUpdates: onlyWhileActiveWithoutIncrementalUpdates,
            skippingUnchangedPublication: false
        ) { eligibleEntries }
    }

    /// `populate(with:for:)` for a whole tree: `entries` selects the
    /// publishable entries of `root` inside the mutation queue, so the walk
    /// never runs on the caller's actor. `root` is an immutable snapshot.
    ///
    /// With `skippingUnchangedPublication` the store is left alone when this
    /// process's last write was this database's identical identity set and no
    /// mutation by either process has happened since (see
    /// `CredentialIdentityPublicationLedger`). Callers pass it only for
    /// in-session refreshes (an edit staged, saved or merged); an unlock or
    /// an explicit refresh always writes, because a change the system makes
    /// on its own cannot be detected.
    static func populate(
        fromTree root: KPGroup,
        entries: @escaping @Sendable (KPGroup) -> [KPEntry],
        for databaseID: UUID,
        onlyWhileActiveWithoutIncrementalUpdates: Bool = false,
        skippingUnchangedPublication: Bool = false
    ) {
        let eligibleEntries: @Sendable () -> [KPEntry] = { entries(root).filter { !$0.isExpired() } }
        #if DEBUG
        notifyPopulateObserver(databaseID: databaseID, eligibleEntries)
        #endif
        enqueuePopulate(
            for: databaseID,
            onlyWhileActiveWithoutIncrementalUpdates: onlyWhileActiveWithoutIncrementalUpdates,
            skippingUnchangedPublication: skippingUnchangedPublication,
            eligibleEntries
        )
    }

    #if DEBUG
    /// Fires for every populate call, skipped or not, in call order. The
    /// entries are computed on the observer queue, off the caller's actor.
    private static func notifyPopulateObserver(
        databaseID: UUID, _ eligibleEntries: @escaping @Sendable () -> [KPEntry]
    ) {
        guard let observer = storeProviderOverrideStorage.getPopulateObserver() else { return }
        let callback = CredentialIdentityStorePopulateCallback { entries in
            observer(databaseID, entries)
        }
        observerCallbackQueue.enqueue {
            let entries = eligibleEntries()
            await MainActor.run {
                callback.invoke(entries)
            }
        }
    }
    #endif

    private static func enqueuePopulate(
        for databaseID: UUID,
        onlyWhileActiveWithoutIncrementalUpdates: Bool,
        skippingUnchangedPublication: Bool,
        _ makeEligibleEntries: @escaping @Sendable () -> [KPEntry]
    ) {
        enqueueMutation(stampsStoreChange: false) { store in
            let capabilities = await store.capabilities()
            guard capabilities.isEnabled else {
                // A provider switched off can come back with an emptied store.
                publicationLedger.recordStoreChanged()
                logger.info("Identity store is not enabled; skipping populate")
                return
            }
            let eligibleEntries = makeEligibleEntries()

            let passwordIds = eligibleEntries.flatMap { passwordIdentities(for: $0, in: databaseID) }
            let passkeyIds = eligibleEntries.compactMap { passkeyIdentity(for: $0, in: databaseID) }

            var databaseIdentities: [any ASCredentialIdentity] = passwordIds
            databaseIdentities.append(contentsOf: passkeyIds)

            var otcCount = 0
            if #available(iOS 18.0, macOS 15.0, *) {
                let otcIds = eligibleEntries.flatMap { oneTimeCodeIdentities(for: $0, in: databaseID) }
                databaseIdentities.append(contentsOf: otcIds)
                otcCount = otcIds.count
            }

            let digest = publicationDigest(of: databaseIdentities, capabilities: capabilities)
            if skippingUnchangedPublication, let digest,
               publicationLedger.isCurrent(databaseID: databaseID, digest: digest) {
                logger.info("Skipped a refresh: the store already holds this database's identities")
                return
            }
            func recordOutcome(_ succeeded: Bool) {
                if succeeded, let digest {
                    publicationLedger.recordPublication(databaseID: databaseID, digest: digest)
                } else {
                    publicationLedger.recordStoreChanged()
                }
            }

            guard capabilities.supportsIncrementalUpdates else {
                // The store owns exactly one database's identities here, so a
                // refresh is a whole-store write and the newly refreshed
                // database becomes the one macOS suggests from.
                if onlyWhileActiveWithoutIncrementalUpdates,
                   DatabaseListStore.activeAutoFillDatabaseID != databaseID {
                    logger.info("Skipped a republish: another database owns the identity store")
                    return
                }
                do {
                    try await replaceWholeStore(with: databaseIdentities, in: store)
                    recordOutcome(true)
                    logger.info("Replaced identity store with \(passwordIds.count) password + \(passkeyIds.count) passkey + \(otcCount) OTC identities for one database (store has no incremental updates)")
                } catch {
                    recordOutcome(false)
                    logger.error("Failed to refresh credential identities: \(error.localizedDescription)")
                }
                return
            }

            guard let storedIdentities = await readableIdentities(in: store) else {
                do {
                    try await refreshWithoutEnumeration(databaseIdentities, for: databaseID, in: store)
                    recordOutcome(true)
                } catch {
                    recordOutcome(false)
                    logger.error("Failed to refresh credential identities: \(error.localizedDescription)")
                }
                return
            }
            let otherDatabaseIdentitiesPresent = storedIdentities.contains { identity in
                guard let recordIdentifier = recordIdentifier(of: identity),
                      case .current(let parsed) = CredentialRecordIdentifier.parse(recordIdentifier)
                else { return false }
                return parsed.databaseID != databaseID
            }
            let unattributedIdentitiesPresent = storedIdentities.contains {
                recordIdentifier(of: $0) == nil
            }

            do {
                if unattributedIdentitiesPresent {
                    logger.warning("Credential identity refresh preserved system identities without readable record identifiers")
                }
                if otherDatabaseIdentitiesPresent || unattributedIdentitiesPresent {
                    // Additive per-database refresh: drop this database's own
                    // (possibly stale) identities plus every legacy bare-UUID
                    // identity, then save the current set. `.unrecognized`
                    // identifiers are left for a later whole-store replace or
                    // `clearStore()` to purge.
                    let identitiesToRemove = storedIdentities.filter { identity in
                        guard let recordIdentifier = recordIdentifier(of: identity) else { return false }
                        switch CredentialRecordIdentifier.parse(recordIdentifier) {
                        case .current(let parsed):
                            return parsed.databaseID == databaseID
                        case .legacy:
                            return true
                        case .unrecognized:
                            return false
                        }
                    }
                    if !identitiesToRemove.isEmpty {
                        try await store.removeCredentialIdentities(identitiesToRemove)
                    }
                    if !databaseIdentities.isEmpty {
                        try await store.saveCredentialIdentities(databaseIdentities)
                    }
                    logger.info("Refreshed one database's identities: removed \(identitiesToRemove.count) stale, saved \(passwordIds.count) password + \(passkeyIds.count) passkey + \(otcCount) OTC identities")
                } else {
                    try await replaceWholeStore(with: databaseIdentities, in: store)
                    logger.info("Populated identity store with \(passwordIds.count) password + \(passkeyIds.count) passkey + \(otcCount) OTC identities")
                }
                recordOutcome(true)
            } catch {
                recordOutcome(false)
                logger.error("Failed to refresh credential identities: \(error.localizedDescription)")
            }
        }
    }

    /// A canonical digest of exactly what a refresh hands the store, or `nil`
    /// for an identity kind it cannot describe (such a set is never skipped).
    private static func publicationDigest(
        of identities: [any ASCredentialIdentity],
        capabilities: CredentialIdentityStoreCapabilities
    ) -> Data? {
        var hasher = SHA256()
        func add(_ string: String) { add(Data(string.utf8)) }
        func add(_ data: Data) {
            var length = UInt64(data.count).bigEndian
            withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
            hasher.update(data: data)
        }
        add(capabilities.supportsIncrementalUpdates ? "incremental" : "whole-store")
        for identity in identities {
            if let password = identity as? ASPasswordCredentialIdentity {
                add("password")
                add(password.serviceIdentifier.identifier)
                add(String(password.serviceIdentifier.type.rawValue))
                add(password.user)
                add(password.recordIdentifier ?? "")
            } else if let passkey = identity as? ASPasskeyCredentialIdentity {
                add("passkey")
                add(passkey.relyingPartyIdentifier)
                add(passkey.userName)
                add(passkey.credentialID)
                add(passkey.userHandle)
                add(passkey.recordIdentifier ?? "")
            } else if #available(iOS 18.0, macOS 15.0, *),
                      let code = identity as? ASOneTimeCodeCredentialIdentity {
                add("one-time-code")
                add(code.serviceIdentifier.identifier)
                add(String(code.serviceIdentifier.type.rawValue))
                add(code.label)
                add(code.recordIdentifier ?? "")
            } else {
                return nil
            }
        }
        return Data(hasher.finalize())
    }

    /// Wipe-everything primitive: empties the entire identity store (global
    /// Quick AutoFill toggle off, the extension's stale legacy/unrecognized-
    /// identifier cleanup, and the Clear AutoFill Entries action).
    static func clearStore() {
        #if DEBUG
        let observer = storeProviderOverrideStorage.getClearObserver()
        if let observer {
            let callback = CredentialIdentityStoreObserverCallback {
                observer()
            }
            observerCallbackQueue.enqueue {
                await MainActor.run {
                    callback.invoke()
                }
            }
        }
        #endif

        enqueueMutation { store in
            guard await store.capabilities().isEnabled else { return }

            do {
                try await store.removeAllCredentialIdentities()
                logger.info("Cleared all credential identities")
            } catch {
                logger.error("Failed to clear credential identities: \(error.localizedDescription)")
            }
        }
    }

    /// Removes the identities that `populate` would publish for `entries`.
    ///
    /// Callers must pass the id of the database the entries live in.
    /// `removeCredentialIdentities(_:)`'s matching semantics are not formally
    /// documented by Apple (empirically, password identities are keyed on
    /// service identifier + user), so the only contract-safe approach is to
    /// rebuild the identities byte-identical to what was published —
    /// including the database-tagged record identifier — and every caller of
    /// this API has the open database at hand, so the id costs nothing.
    static func removeIdentities(for entries: [KPEntry], in databaseID: UUID) {
        enqueueMutation { store in
            let capabilities = await store.capabilities()
            guard capabilities.isEnabled else { return }
            guard capabilities.supportsIncrementalUpdates else {
                await clearWholeStoreInPlaceOfTargetedRemoval(in: store)
                return
            }

            let passwordIds = entries.flatMap { passwordIdentities(for: $0, in: databaseID) }
            let passkeyIds = entries.compactMap { passkeyIdentity(for: $0, in: databaseID) }

            var identitiesToRemove: [any ASCredentialIdentity] = passwordIds
            identitiesToRemove.append(contentsOf: passkeyIds)
            if #available(iOS 18.0, macOS 15.0, *) {
                identitiesToRemove.append(contentsOf: entries.flatMap {
                    oneTimeCodeIdentities(for: $0, in: databaseID)
                })
            }
            guard !identitiesToRemove.isEmpty else { return }

            do {
                try await store.removeCredentialIdentities(identitiesToRemove)
                logger.info("Removed credential identities for entries")
            } catch {
                logger.error("Failed to remove credential identities: \(error.localizedDescription)")
            }
        }
    }

    /// Targeted per-database removal: enumerates the system store and removes
    /// exactly the identities whose record identifier is tagged with
    /// `databaseID`. Works with every database locked — enumeration reads
    /// only the OS-managed store; no entry data or decryption is involved.
    /// Without incremental updates, or when the store cannot be enumerated,
    /// the store is cleared instead.
    ///
    /// Legacy bare-UUID identifiers carry no database attribution, so they
    /// are skipped by default; pass `includingLegacyIdentifiers: true` when
    /// the caller knows the store's legacy identities belong to `databaseID`
    /// (they can only have been published by the active database — e.g.
    /// slice 04's per-database refresh, or disabling the active database).
    /// `.unrecognized` (stale) identifiers are left untouched; a later
    /// whole-store replace (a refresh that finds no other database's
    /// identities, or `clearStore()`) purges them.
    static func removeIdentities(forDatabase databaseID: UUID, includingLegacyIdentifiers: Bool = false) {
        #if DEBUG
        let observer = storeProviderOverrideStorage.getRemoveDatabaseObserver()
        if let observer {
            let callback = CredentialIdentityStoreObserverCallback {
                observer(databaseID, includingLegacyIdentifiers)
            }
            observerCallbackQueue.enqueue {
                await MainActor.run {
                    callback.invoke()
                }
            }
        }
        #endif

        enqueueMutation { store in
            let capabilities = await store.capabilities()
            guard capabilities.isEnabled else {
                logger.info("Identity store is not enabled; skipping targeted removal")
                return
            }
            guard capabilities.supportsIncrementalUpdates,
                  let storedIdentities = await readableIdentities(in: store) else {
                await clearWholeStoreInPlaceOfTargetedRemoval(in: store)
                return
            }

            let identitiesToRemove = storedIdentities.filter { identity in
                guard let recordIdentifier = recordIdentifier(of: identity) else { return false }
                switch CredentialRecordIdentifier.parse(recordIdentifier) {
                case .current(let parsed):
                    return parsed.databaseID == databaseID
                case .legacy:
                    return includingLegacyIdentifiers
                case .unrecognized:
                    return false
                }
            }

            guard !identitiesToRemove.isEmpty else { return }

            do {
                try await store.removeCredentialIdentities(identitiesToRemove)
                logger.info("Removed \(identitiesToRemove.count) credential identities for one database")
            } catch {
                logger.error("Failed to remove credential identities: \(error.localizedDescription)")
            }
        }
    }

    /// Removes every published identity whose `recordIdentifier` equals the
    /// given string exactly. An entry publishes its password, passkey, and
    /// one-time-code identities under one identifier string, so this removes
    /// all suggestion types for exactly one entry — used by the extension when
    /// a tapped suggestion's entry no longer exists in its successfully
    /// unlocked database: the single stale suggestion disappears without
    /// touching the rest of the store.
    /// Like `removeIdentities(forDatabase:)` this works purely by store
    /// enumeration, so it needs no entry data and works while every database
    /// is locked, and it degrades to clearing the store where incremental
    /// updates are unsupported or the store cannot be enumerated.
    static func removeIdentity(withRecordIdentifier recordIdentifier: String) {
        #if DEBUG
        let observer = storeProviderOverrideStorage.getRemoveIdentityObserver()
        if let observer {
            let callback = CredentialIdentityStoreObserverCallback {
                observer(recordIdentifier)
            }
            observerCallbackQueue.enqueue {
                await MainActor.run {
                    callback.invoke()
                }
            }
        }
        #endif

        enqueueMutation { store in
            let capabilities = await store.capabilities()
            guard capabilities.isEnabled else {
                logger.info("Identity store is not enabled; skipping single-identity removal")
                return
            }
            guard capabilities.supportsIncrementalUpdates,
                  let storedIdentities = await readableIdentities(in: store) else {
                await clearWholeStoreInPlaceOfTargetedRemoval(in: store)
                return
            }

            let identitiesToRemove = storedIdentities.filter {
                Self.recordIdentifier(of: $0) == recordIdentifier
            }
            guard !identitiesToRemove.isEmpty else { return }

            do {
                try await store.removeCredentialIdentities(identitiesToRemove)
                logger.info("Removed \(identitiesToRemove.count) stale credential identities for one record identifier")
            } catch {
                logger.error("Failed to remove credential identities: \(error.localizedDescription)")
            }
        }
    }

    /// A whole-store write. An empty identity set clears the store rather
    /// than replacing it with nothing.
    private static func replaceWholeStore(
        with identities: [any ASCredentialIdentity],
        in store: any CredentialIdentityStoreProviding
    ) async throws {
        if identities.isEmpty {
            try await store.removeAllCredentialIdentities()
        } else {
            try await store.replaceCredentialIdentities(identities)
        }
    }

    /// `nil` when the store cannot be enumerated. That is a state of its own,
    /// never an empty store: callers must not infer what the store holds.
    private static func readableIdentities(
        in store: any CredentialIdentityStoreProviding
    ) async -> [any ASCredentialIdentity]? {
        do {
            return try await store.credentialIdentities()
        } catch {
            logger.warning("Credential identity store cannot be enumerated: \(String(describing: error))")
            return nil
        }
    }

    /// Per-database refresh for an incremental store that cannot be
    /// enumerated. The database registry stands in for the store's contents:
    /// only AutoFill-enabled databases publish, so with no other one enabled
    /// nothing else belongs in the store and a whole-store replace is exact.
    /// Otherwise the save is additive and leaves every other identity alone,
    /// including this database's own stale ones, which stay until a targeted
    /// removal or `clearStore()` empties the store.
    private static func refreshWithoutEnumeration(
        _ identities: [any ASCredentialIdentity],
        for databaseID: UUID,
        in store: any CredentialIdentityStoreProviding
    ) async throws {
        let anotherDatabasePublishes = DatabaseListStore.autoFillEnabledDatabases.contains { $0.id != databaseID }
        if anotherDatabasePublishes {
            if !identities.isEmpty {
                try await store.saveCredentialIdentities(identities)
            }
            logger.info("Saved \(identities.count) identities for one database without enumerating the store")
        } else {
            try await replaceWholeStore(with: identities, in: store)
            logger.info("Replaced identity store with \(identities.count) identities for the only AutoFill database (store cannot be enumerated)")
        }
    }

    /// Targeted removal needs both store enumeration and
    /// `removeCredentialIdentities`. Without incremental updates neither is
    /// supported, and an incremental store that cannot be enumerated cannot
    /// say which identities to remove. Clearing is the only reduction
    /// available; suggestions come back on the next unlock of an
    /// AutoFill-enabled database.
    private static func clearWholeStoreInPlaceOfTargetedRemoval(
        in store: any CredentialIdentityStoreProviding
    ) async {
        do {
            try await store.removeAllCredentialIdentities()
            logger.info("Cleared the identity store in place of a targeted removal")
        } catch {
            logger.error("Failed to clear credential identities: \(error.localizedDescription)")
        }
    }

    /// Some OS releases return private `SFPasswordCredentialIdentity`
    /// instances from enumeration. Where they conform to the public protocol
    /// at all, they can omit its newer Objective-C accessor at runtime. Check
    /// the selector before dispatching through the Swift property.
    static func recordIdentifier(of identity: any ASCredentialIdentity) -> String? {
        guard let object = identity as? NSObject,
              object.responds(to: Selector(("recordIdentifier"))) else {
            return nil
        }
        return identity.recordIdentifier
    }

    // MARK: - One-time code identities

    @available(iOS 18.0, macOS 15.0, *)
    static func oneTimeCodeIdentities(for entry: KPEntry, in databaseID: UUID) -> [ASOneTimeCodeCredentialIdentity] {
        guard entry.hasTOTP else { return [] }

        var seenHosts = Set<String>()
        // The exact host, so a code field on `vt.example.com` is not answered
        // with every entry under `example.com`.
        let hosts = CredentialMatcher.webURLs(of: entry)
            .compactMap { SiteHost(publishableWebURL: $0)?.name }
            .filter { seenHosts.insert($0).inserted }

        // The system list shows only this label, so the title alone cannot
        // tell two accounts on one site apart.
        let label: String
        if entry.title.isEmpty {
            label = entry.username
        } else if entry.username.isEmpty || entry.username == entry.title {
            label = entry.title
        } else {
            label = "\(entry.title) (\(entry.username))"
        }
        guard !label.isEmpty else { return [] }

        let recordIdentifier = CredentialRecordIdentifier(databaseID: databaseID, entryID: entry.id).encoded
        return hosts.map { host in
            ASOneTimeCodeCredentialIdentity(
                serviceIdentifier: ASCredentialServiceIdentifier(identifier: host, type: .domain),
                label: label,
                recordIdentifier: recordIdentifier
            )
        }
    }

    // MARK: - Passkey identities

    static func passkeyIdentity(for entry: KPEntry, in databaseID: UUID) -> ASPasskeyCredentialIdentity? {
        guard let passkey = entry.passkeyCredential,
              let credentialIDData = passkey.credentialIDData,
              let userHandleData = passkey.userHandleData
        else { return nil }

        let rpID = passkey.relyingParty.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rpID.isEmpty else { return nil }

        return ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: rpID,
            userName: passkey.username,
            credentialID: credentialIDData,
            userHandle: userHandleData,
            recordIdentifier: CredentialRecordIdentifier(databaseID: databaseID, entryID: entry.id).encoded
        )
    }

    // MARK: - Internal (visible to tests via @testable import)

    static func passwordIdentities(for entry: KPEntry, in databaseID: UUID) -> [ASPasswordCredentialIdentity] {
        let username = entry.username.isEmpty ? entry.title : entry.username
        guard !username.isEmpty else { return [] }
        guard entry.hasPassword else { return [] }

        let hosts = Set(CredentialMatcher.webURLs(of: entry).compactMap { SiteHost($0) }.filter(\.isPublishable).map(\.name))
        guard !hosts.isEmpty else { return [] }

        return hosts.sorted().map { host in
            // The system prints a URL identifier's host under the suggestion,
            // which is all that tells the subdomains of one site apart.
            let serviceIdentifier = ASCredentialServiceIdentifier(identifier: "https://\(host)", type: .URL)
            return ASPasswordCredentialIdentity(
                serviceIdentifier: serviceIdentifier,
                user: username,
                recordIdentifier: CredentialRecordIdentifier(databaseID: databaseID, entryID: entry.id).encoded
            )
        }
    }
}
