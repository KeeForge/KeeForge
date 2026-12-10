// In-memory `CredentialIdentityStoreProviding` fake shared by the
// CredentialIdentityStoreManager / DatabaseListStore / DatabaseViewModel suites.
//
// Install it via `CredentialIdentityStoreManager.storeProviderOverride`
// (a `@MainActor` static — assign with `await MainActor.run { … }` from
// non-main contexts) and reset the override to nil in setUp/tearDown.
// The manager's operations are fire-and-forget `Task`s, so positive
// assertions await an expectation fulfilled from `onMutation`; negative
// assertions install an `XCTFail`-ing hook and await the manager barrier.
//
// A lock-guarded class is deliberately preferred over an actor: the
// protocol's `[any ASCredentialIdentity]` parameters are non-Sendable
// AuthenticationServices types, and a lock-based `@unchecked Sendable`
// class avoids sending them across an actor boundary.
@preconcurrency import AuthenticationServices
import Foundation
import XCTest
@testable import KeeForge

final class FakeCredentialIdentityStore: CredentialIdentityStoreProviding, @unchecked Sendable {
    private let lock = NSLock()

    private var _isEnabledValue = true
    private var _supportsIncrementalUpdatesValue = true
    private var _stored: [any ASCredentialIdentity] = []
    private var _calls: [String] = []
    private var _removedIdentityBatches: [[any ASCredentialIdentity]] = []
    private var _onMutation: (@Sendable () -> Void)?
    private var _onEnumerate: (@Sendable () -> Void)?
    private var _enumerationError: CredentialIdentityStoreReadError?
    private var _writeError: (any Error)?
    private var _stalledCapabilitiesReads = 0
    private var _activeMutations = 0
    private var _maxConcurrentMutations = 0
    private var _mutationDelayNanoseconds: UInt64 = 0

    /// Mirrors `ASCredentialIdentityStore.state().isEnabled`. Set false to
    /// simulate the provider being disabled in system AutoFill settings.
    var isEnabledValue: Bool {
        get { lock.withLock { _isEnabledValue } }
        set { lock.withLock { _isEnabledValue = newValue } }
    }

    /// Mirrors `ASCredentialIdentityStore.state().supportsIncrementalUpdates`.
    /// Set false to simulate macOS, where enumeration and targeted removal are
    /// unavailable and every write is a whole-store replace.
    var supportsIncrementalUpdatesValue: Bool {
        get { lock.withLock { _supportsIncrementalUpdatesValue } }
        set { lock.withLock { _supportsIncrementalUpdatesValue = newValue } }
    }

    /// The store contents. Settable so tests can seed multi-database state
    /// directly (e.g. identities built by the real builders plus hand-made
    /// legacy/garbage-identifier identities).
    var stored: [any ASCredentialIdentity] {
        get { lock.withLock { _stored } }
        set { lock.withLock { _stored = newValue } }
    }

    /// Names of the mutating store methods, in call order:
    /// "replaceCredentialIdentities", "saveCredentialIdentities",
    /// "removeCredentialIdentities", "removeAllCredentialIdentities".
    /// (`isEnabled()` and `credentialIdentities()` are not recorded, so call
    /// sequences of mutations can be asserted exactly.)
    var calls: [String] {
        lock.withLock { _calls }
    }

    var removedIdentityBatches: [[any ASCredentialIdentity]] {
        lock.withLock { _removedIdentityBatches }
    }

    /// Invoked after every mutating call (replace/save/remove/removeAll),
    /// outside the lock. Fulfill an expectation here for positive
    /// assertions; `XCTFail` here for negative ones.
    var onMutation: (@Sendable () -> Void)? {
        get { lock.withLock { _onMutation } }
        set { lock.withLock { _onMutation = newValue } }
    }

    /// When set, `replaceCredentialIdentities` and `saveCredentialIdentities`
    /// record the call and throw this error instead of mutating `stored`.
    var writeError: (any Error)? {
        get { lock.withLock { _writeError } }
        set { lock.withLock { _writeError = newValue } }
    }

    /// Invoked inside `credentialIdentities()` after the enumeration
    /// snapshot is taken but before it is returned, outside the lock —
    /// mutating `stored` from this hook simulates the store being changed
    /// externally between enumerate and mutate (the caller still sees the
    /// stale, pre-hook snapshot).
    var onEnumerate: (@Sendable () -> Void)? {
        get { lock.withLock { _onEnumerate } }
        set { lock.withLock { _onEnumerate = newValue } }
    }

    /// Set to simulate iOS and macOS 27.0.1, where an incremental store
    /// returns objects without `ASCredentialIdentity` conformance and the
    /// production store throws instead of returning them.
    var enumerationError: CredentialIdentityStoreReadError? {
        get { lock.withLock { _enumerationError } }
        set { lock.withLock { _enumerationError = newValue } }
    }

    /// How many upcoming `capabilities()` calls stall for a minute before
    /// answering, like the iOS 27.0 simulator's first `state()` of a launch.
    var stalledCapabilitiesReads: Int {
        get { lock.withLock { _stalledCapabilitiesReads } }
        set { lock.withLock { _stalledCapabilitiesReads = newValue } }
    }

    var mutationDelayNanoseconds: UInt64 {
        get { lock.withLock { _mutationDelayNanoseconds } }
        set { lock.withLock { _mutationDelayNanoseconds = newValue } }
    }

    var maxConcurrentMutations: Int {
        lock.withLock { _maxConcurrentMutations }
    }

    // MARK: - CredentialIdentityStoreProviding

    func capabilities() async -> CredentialIdentityStoreCapabilities {
        let stalls = lock.withLock {
            defer { _stalledCapabilitiesReads = max(0, _stalledCapabilitiesReads - 1) }
            return _stalledCapabilitiesReads > 0
        }
        if stalls {
            try? await Task.sleep(for: .seconds(60))
        }
        return CredentialIdentityStoreCapabilities(
            isEnabled: isEnabledValue,
            supportsIncrementalUpdates: supportsIncrementalUpdatesValue
        )
    }

    func replaceCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws {
        await beginMutation()
        defer { endMutation() }
        let (hook, error): ((@Sendable () -> Void)?, (any Error)?) = lock.withLock {
            _calls.append("replaceCredentialIdentities")
            if let error = _writeError { return (_onMutation, error) }
            _stored = identities
            return (_onMutation, nil)
        }
        hook?()
        if let error { throw error }
    }

    func saveCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws {
        await beginMutation()
        defer { endMutation() }
        let (hook, error): ((@Sendable () -> Void)?, (any Error)?) = lock.withLock {
            _calls.append("saveCredentialIdentities")
            if let error = _writeError { return (_onMutation, error) }
            // Append-or-overwrite: an incoming identity replaces a stored one
            // with the same identity key (type + record identifier + service
            // scope), mirroring the system store's save semantics closely
            // enough for refresh tests.
            let incomingKeys = Set(identities.map(Self.identityKey))
            _stored.removeAll { incomingKeys.contains(Self.identityKey($0)) }
            _stored.append(contentsOf: identities)
            return (_onMutation, nil)
        }
        hook?()
        if let error { throw error }
    }

    func removeCredentialIdentities(_ identities: [any ASCredentialIdentity]) async throws {
        await beginMutation()
        defer { endMutation() }
        let hook = lock.withLock {
            _calls.append("removeCredentialIdentities")
            _removedIdentityBatches.append(identities)
            // Drop stored identities carrying any of the removed identities'
            // record identifiers (all of the manager's removal paths key on
            // the record identifier).
            let removedIdentifiers = Set(identities.compactMap(\.recordIdentifier))
            _stored.removeAll { identity in
                guard let recordIdentifier = identity.recordIdentifier else { return false }
                return removedIdentifiers.contains(recordIdentifier)
            }
            return _onMutation
        }
        hook?()
    }

    func removeAllCredentialIdentities() async throws {
        await beginMutation()
        defer { endMutation() }
        let hook = lock.withLock {
            _calls.append("removeAllCredentialIdentities")
            _stored = []
            return _onMutation
        }
        hook?()
    }

    func credentialIdentities() async throws -> [any ASCredentialIdentity] {
        let (snapshot, hook, error) = lock.withLock {
            (_stored, _onEnumerate, _enumerationError)
        }
        hook?()
        if let error { throw error }
        return snapshot
    }

    // MARK: - Helpers

    private func beginMutation() async {
        let delay = lock.withLock { () -> UInt64 in
            _activeMutations += 1
            _maxConcurrentMutations = max(_maxConcurrentMutations, _activeMutations)
            return _mutationDelayNanoseconds
        }
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
    }

    private func endMutation() {
        lock.withLock { _activeMutations -= 1 }
    }

    /// Composite key identifying one stored identity for save-overwrite
    /// purposes. Includes the service scope because one entry publishes
    /// several password identities (one per domain) under a single record
    /// identifier.
    private static func identityKey(_ identity: any ASCredentialIdentity) -> String {
        let recordIdentifier = identity.recordIdentifier ?? ""
        if let password = identity as? ASPasswordCredentialIdentity {
            return "password|\(password.serviceIdentifier.identifier)|\(password.user)|\(recordIdentifier)"
        }
        if let passkey = identity as? ASPasskeyCredentialIdentity {
            return "passkey|\(passkey.relyingPartyIdentifier)|\(passkey.userName)|\(recordIdentifier)"
        }
        if #available(iOS 18.0, macOS 15.0, *),
           let oneTimeCode = identity as? ASOneTimeCodeCredentialIdentity {
            return "otc|\(oneTimeCode.serviceIdentifier.identifier)|\(oneTimeCode.label)|\(recordIdentifier)"
        }
        return "other|\(type(of: identity))|\(recordIdentifier)"
    }
}

@MainActor
extension XCTestCase {
    /// Drains process-wide identity work before and after resetting its test seams.
    func resetCredentialIdentityStoreState() async {
        await CredentialIdentityStoreManager.waitForPendingMutations()
        CredentialIdentityStoreManager.populateObserver = nil
        CredentialIdentityStoreManager.clearObserver = nil
        CredentialIdentityStoreManager.removeDatabaseObserver = nil
        CredentialIdentityStoreManager.removeIdentityObserver = nil
        CredentialIdentityStoreManager.storeProviderOverride = nil
        await CredentialIdentityStoreManager.waitForPendingMutations()
    }
}
