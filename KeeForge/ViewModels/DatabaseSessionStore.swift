import Foundation
import Observation

@MainActor @Observable
final class DatabaseSessionStore {
    private var sessionsByID: [UUID: DatabaseViewModel] = [:]
    private var openingOrder: [UUID] = []
    /// The iOS shell's selection; Mac windows hold their sessions directly and never read it.
    var activeSessionID: UUID?

    @ObservationIgnored private let makeSession: @MainActor (DatabaseReference) -> DatabaseViewModel
    @ObservationIgnored private var pendingUploadDrain: (@MainActor (DatabaseReference) async -> Void)?

    init(
        makeSession: @escaping @MainActor (DatabaseReference) -> DatabaseViewModel = {
            DatabaseViewModel(databaseReference: $0)
        }
    ) {
        self.makeSession = makeSession
    }

    func installListHooks(on list: DatabaseListViewModel) {
        list.referencesDidChange = { [weak self] references in
            self?.retireSessionsMissingFromDatabaseList(references.map(\.id))
            self?.reconcileReferences(references)
        }
        list.autoFillEnabledRefreshHandler = { [weak self] id in
            self?.session(for: id)?.populateCredentialStoreIfUnlocked()
        }
        list.pendingUploadsDidChange = { [weak self] ids in self?.refreshPendingUploads(for: ids) }
        pendingUploadDrain = { [weak list] reference in
            _ = await list?.pushPendingChanges(for: reference, presentsAlert: false)
        }
        for session in sessionsByID.values { session.pendingUploadDrain = pendingUploadDrain }
        if list.registryReadError == nil {
            retireSessionsMissingFromDatabaseList(list.databases.map(\.id))
            reconcileReferences(list.databases)
        }
    }

    func reconcileReferences(_ references: [DatabaseReference]) {
        for reference in references {
            sessionsByID[reference.id]?.reconcileReference(reference)
        }
    }

    func resetInactivityTimer(for databaseID: UUID) {
        sessionsByID[databaseID]?.resetInactivityTimer()
    }

    var activeSession: DatabaseViewModel? {
        activeSessionID.flatMap { sessionsByID[$0] }
    }

    var openSessions: [DatabaseViewModel] {
        openingOrder.compactMap { sessionsByID[$0] }
    }

    func session(for id: UUID) -> DatabaseViewModel? {
        sessionsByID[id]
    }

    func handleAppDidBecomeActive() {
        for session in openSessions {
            session.didManuallyLock = false
            #if os(macOS)
            session.handleMacAppDidBecomeActive()
            #else
            session.handleSceneDidBecomeActive()
            #endif
            session.refreshSharedDatabaseCacheIfPossible()
            Task { await session.adoptChangedCloudCacheIfPossible() }
        }
    }

    /// A drain runs after AutoFill saved, so the shared cache may now hold a
    /// change the open session lacks.
    func refreshPendingUploads(for databaseIDs: Set<UUID>) {
        for id in databaseIDs {
            guard let session = sessionsByID[id] else { continue }
            session.refreshPendingUploadState()
            Task { await session.adoptChangedCloudCacheIfPossible() }
        }
    }

    func handleAppDidEnterBackground() {
        for session in openSessions {
            session.handleSceneDidEnterBackground()
        }
    }

    func resetInactivityTimers() {
        for session in openSessions {
            session.resetInactivityTimer()
        }
    }

    func refreshCredentials() {
        for session in openSessions {
            session.populateCredentialStoreIfUnlocked()
        }
    }

    func setSortOrder(_ order: DatabaseViewModel.SortOrder) {
        for session in openSessions {
            session.sortOrder = order
        }
    }

    func setSortAscending(_ ascending: Bool) {
        for session in openSessions {
            session.sortAscending = ascending
        }
    }

    func setShowsPasswordStrengthInLists(_ shows: Bool) {
        for session in openSessions {
            session.showsPasswordStrengthInLists = shows
        }
    }

    func setSearchesProtectedFields(_ searchesProtectedFields: Bool) {
        for session in openSessions {
            session.searchesProtectedFields = searchesProtectedFields
        }
    }

    func retireSessionsMissingFromDatabaseList(_ databaseIDs: [UUID]) {
        let retainedIDs = Set(databaseIDs)
        for id in openingOrder where !retainedIDs.contains(id) {
            retire(id, force: true)
        }
    }

    @discardableResult
    func open(_ reference: DatabaseReference) -> DatabaseViewModel {
        if let session = sessionsByID[reference.id] { return session }
        return adopt(makeSession(reference))
    }

    // Adoption must not replace a different live session for the same database.
    @discardableResult
    func adopt(_ session: DatabaseViewModel) -> DatabaseViewModel {
        let id = session.databaseReference.id
        precondition(sessionsByID[id] == nil || sessionsByID[id] === session)
        if sessionsByID[id] == nil {
            session.pendingUploadDrain = pendingUploadDrain
            sessionsByID[id] = session
            openingOrder.append(id)
        }
        return session
    }

    // A deferred lock retains the session and selection; force discards unsaved work.
    @discardableResult
    func retire(_ id: UUID, force: Bool = false) -> Bool {
        if let session = sessionsByID[id], session.state != .locked {
            if force {
                session.lock()
            } else {
                session.lockForDatabaseTransition()
            }
            guard session.state == .locked else { return false }
        }
        sessionsByID.removeValue(forKey: id)
        openingOrder.removeAll { $0 == id }
        if activeSessionID == id {
            activeSessionID = nil
        }
        return true
    }
}
