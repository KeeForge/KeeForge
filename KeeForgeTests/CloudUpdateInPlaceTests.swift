import CryptoKit
import KDBXKit
import SwiftUI
import XCTest
@testable import KeeForge

/// Coming back to an open cloud database whose cloud copy changed meanwhile.
@MainActor
final class CloudUpdateInPlaceTests: XCTestCase {
    private let password = KDBXTestFixture.test.password

    override func setUp() async throws {
        try await super.setUp()
        await reset()
    }

    override func tearDown() async throws {
        await reset()
        try await super.tearDown()
    }

    private func reset() async {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        try? PendingUploadQueue.clearAll()
        await resetCredentialIdentityStoreState()
    }

    func testANewerCopyReplacesTheOpenTreeOnTheSameScreen() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let root = try XCTUnwrap(vm.currentRootGroup)
        let shown = try XCTUnwrap(root.allEntries.first)
        vm.workspace.navigationPath = [.entry(shown.id)]
        remote.replace(with: try variant { root in
            Self.edit(shown.id, in: root) { $0.username = "changed-elsewhere" }
            root.entries.append(KPEntry(title: "Added elsewhere"))
        })
        let watcher = Task { @MainActor in
            while Task.isCancelled == false {
                if vm.state != .unlocked { return true }
                await Task.yield()
            }
            return false
        }

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        watcher.cancel()
        let leftTheOpenState = await watcher.value
        XCTAssertFalse(leftTheOpenState, "The workspace must not be torn down")
        XCTAssertEqual(vm.entry(withID: shown.id)?.username, "changed-elsewhere")
        XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Added elsewhere" } == true)
        XCTAssertEqual(vm.workspace.navigationPath, [.entry(shown.id)])
        XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(remote.bytes))
        XCTAssertEqual(vm.appliedCloudUpdate?.changedShownEntry, true)
        XCTAssertNil(vm.cloudUpdateHold)
    }

    func testAnUnrelatedChangeDoesNotSayTheShownEntryChanged() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let shown = try XCTUnwrap(vm.currentRootGroup?.allEntries.first)
        vm.workspace.selectedEntryID = shown.id
        remote.replace(with: try variant { $0.entries.append(KPEntry(title: "Added elsewhere")) })

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        XCTAssertEqual(vm.workspace.selectedEntryID, shown.id)
        XCTAssertEqual(vm.appliedCloudUpdate?.changedShownEntry, false)
        let update = try XCTUnwrap(vm.appliedCloudUpdate)
        vm.dismissAppliedCloudUpdate(update)
        XCTAssertNil(vm.appliedCloudUpdate)
    }

    func testAnUnchangedCloudCopySaysNothing() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let before = try XCTUnwrap(vm.rootGroup)

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        XCTAssertTrue(vm.rootGroup === before)
        XCTAssertNil(vm.appliedCloudUpdate)
        XCTAssertNil(vm.cloudUpdateHold)
    }

    /// An unchanged form was filled from the old entry, so saving it later would put old values back.
    func testAnOpenEditorHoldsTheNewerCopyUntilItCloses() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let before = try XCTUnwrap(vm.rootGroup)
        let editor = UUID()
        vm.setEditorIsOpen(true, editorID: editor)
        remote.replace(with: try variant { $0.entries.append(KPEntry(title: "Added elsewhere")) })

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        XCTAssertTrue(vm.rootGroup === before)
        XCTAssertEqual(vm.cloudUpdateHold, .editing)
        XCTAssertNil(vm.appliedCloudUpdate)

        vm.setEditorIsOpen(false, editorID: editor)
        try await waitUntil { vm.appliedCloudUpdate != nil }
        XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Added elsewhere" } == true)
        XCTAssertNil(vm.cloudUpdateHold)
    }

    func testUnsavedChangesAreNeverReplacedAndDiscardingThemOpensTheNewerCopy() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        try vm.applyEntryEdit(.createEntry(parentGroupID: XCTUnwrap(vm.visibleRootGroupID),
            draft: EntryDraftPayload(title: "Unsaved", password: "p")))
        remote.replace(with: try variant { $0.entries.append(KPEntry(title: "Added elsewhere")) })

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        XCTAssertTrue(vm.isDirty)
        XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Unsaved" } == true)
        XCTAssertEqual(vm.cloudUpdateHold, .editing)

        vm.discardDraft()
        try await waitUntil { vm.appliedCloudUpdate != nil }
        XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Added elsewhere" } == true)
    }

    func testACopyUnderAnotherMasterKeyWaitsForAnUnlock() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let before = try XCTUnwrap(vm.rootGroup)
        remote.replace(with: try variant(compositeKey: SymmetricKey(size: .bits256)) { _ in })

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertTrue(vm.rootGroup === before)
        XCTAssertEqual(vm.cloudUpdateHold, .differentKey)
        vm.lock()
        XCTAssertNil(vm.cloudUpdateHold)
    }

    func testACopyThatCannotBeOpenedSaysSoAndKeepsTheOpenDatabase() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let before = try XCTUnwrap(vm.rootGroup)
        remote.replace(with: Data("not a database".utf8))

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertTrue(vm.rootGroup === before)
        XCTAssertEqual(vm.cloudUpdateHold, .unreadable)
        XCTAssertFalse(CloudUpdateHold.unreadable.needsUnlock, "Unlocking opens the same bytes")

        remote.replace(with: try variant { $0.entries.append(KPEntry(title: "Repaired")) })
        await vm.refreshSharedDatabaseCacheIfPossible()?.value
        XCTAssertNil(vm.cloudUpdateHold)
        XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Repaired" } == true)
    }

    func testAYubiKeySessionWaitsForAnUnlock() async throws {
        let bundle = Bundle(for: Self.self)
        let remote = Remote(try KDBXTestFixture.challengeResponse.data(in: bundle))
        var reference = try makeReference()
        reference.hardwareKey = HardwareKeyConfiguration(transport: .nfc, slot: .two)
        DatabaseListStore.testUpsert(reference)
        let vm = DatabaseViewModel(
            databaseReference: reference,
            cloudSyncOperation: remote.operation,
            hardwareKeyResponseOperation: { challenge, _ in YubiKeyEmulator.response(to: challenge) },
            hardwareKeyTransportsProvider: { [.nfc] }
        )
        defer { vm.lock() }
        await vm.unlock(password: KDBXTestFixture.challengeResponse.password)
        XCTAssertTrue(vm.sessionUsesHardwareKey)
        let before = try XCTUnwrap(vm.rootGroup)
        remote.replace(with: try KDBXTestFixture.challengeResponseAESKDF.data(in: bundle))

        await vm.refreshSharedDatabaseCacheIfPossible()?.value

        XCTAssertTrue(vm.rootGroup === before)
        XCTAssertEqual(vm.cloudUpdateHold, .hardwareKey)
    }

    func testAFailedCheckShowsNoNewMessageUnlessTheSignInMustBeRenewed() async throws {
        for (status, banner) in [
            (CloudSyncResolution.Status.offlineCached, nil),
            (.cachedWithError("Server error"), nil),
            (.disconnectedCached, CloudSyncResolution.disconnectedCachedBannerMessage),
        ] {
            let remote = Remote(try fixtureData())
            let vm = try await openSession(remote)
            remote.fail(with: status)

            await vm.refreshSharedDatabaseCacheIfPossible()?.value

            XCTAssertEqual(vm.cloudSyncBannerText, banner, "\(status)")
            XCTAssertNil(vm.appliedCloudUpdate)
            XCTAssertNil(vm.cloudUpdateHold)
            vm.lock()
        }
    }

    func testSyncWhenOpeningOffNeverContactsTheCloudOnReturn() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote, policy: .manual)
        defer { vm.lock() }
        let before = try XCTUnwrap(vm.rootGroup)
        let calls = remote.callCount
        remote.replace(with: try variant { $0.entries.append(KPEntry(title: "Added elsewhere")) })
        let store = DatabaseSessionStore()
        store.adopt(vm)

        XCTAssertNil(vm.refreshSharedDatabaseCacheIfPossible())
        store.handleAppDidBecomeActive()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(remote.callCount, calls)
        XCTAssertTrue(vm.rootGroup === before)
        XCTAssertNil(vm.cloudUpdateHold)
        XCTAssertNil(vm.appliedCloudUpdate)
    }

    func testScreensWhoseSubjectIsGoneAreLeft() {
        let (kept, gone, entry) = (UUID(), UUID(), UUID())
        let workspace = DatabaseWorkspaceState()
        func leave(recycled: Set<UUID> = []) {
            workspace.leaveScreens(groupIsGone: { $0 == gone }, tagIsGone: { $0 == "gone" },
                                   entryIsRecycled: { recycled.contains($0) })
        }
        workspace.navigationPath = [.group(kept), .group(gone), .entry(entry)]
        leave()
        XCTAssertEqual(workspace.navigationPath, [.group(kept)])

        workspace.navigationPath = [.tag("kept"), .entry(entry)]
        leave()
        XCTAssertEqual(workspace.navigationPath, [.tag("kept"), .entry(entry)])
        leave(recycled: [entry])
        XCTAssertEqual(workspace.navigationPath, [.tag("kept")])

        workspace.navigationPath = [.tag("gone")]
        workspace.selectedEntryID = entry
        leave(recycled: [entry])
        XCTAssertEqual(workspace.navigationPath, [])
        XCTAssertNil(workspace.selectedEntryID)
    }

    #if os(macOS)
    func testTheMacStatusLineSaysWhatHappened() {
        let now = Date(timeIntervalSince1970: 10_000)
        var state = MacDatabaseStatus.State()
        state.storage = .cloud(provider: "Dropbox")
        state.canLock = true
        state.updatedAt = now.addingTimeInterval(-59)
        XCTAssertEqual(MacDatabaseStatus(state, now: now).line.state, String(localized: "Updated just now"))
        state.updatedAt = now.addingTimeInterval(-60)
        XCTAssertNotEqual(MacDatabaseStatus(state, now: now).line.state, String(localized: "Updated just now"))

        state.cloudUpdateHold = .editing
        let editing = MacDatabaseStatus(state, now: now)
        XCTAssertEqual(editing.line.state, String(localized: "Newer version available"))
        XCTAssertEqual(editing.notices.map(\.kind), [.cloudUpdate])
        XCTAssertNil(editing.notices.first?.action)
        XCTAssertEqual(editing.notices.first?.detail, CloudUpdateHold.editing.detail)
        state.cloudUpdateHold = .differentKey
        XCTAssertEqual(MacDatabaseStatus(state, now: now).notices.first?.action, .lockDatabase)
    }
    #endif

    /// The Move to Group sheet lists the groups of the old tree; one the newer copy lacks would move nothing.
    #if os(macOS)
    func testAnOpenMoveSheetHoldsTheNewerCopyUntilItCloses() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let presentation = MacWorkspacePresentation()
        let window = NSWindow()
        let sheets = MacWorkspaceSheets(session: vm, presentation: presentation) { window }
        sheets.present = { shell, parent, completion in
            shell.presentWindow = { _, _, _ in }
            shell.begin(on: parent, completion: completion)
        }
        sheets.start()
        defer { sheets.invalidate() }
        presentation.pendingMove = .entry(try XCTUnwrap(vm.currentRootGroup?.allEntries.first).id)
        try await waitUntil { sheets.sheet != nil }

        try await assertHeldUntilClosed(vm, remote) { sheets.sheet?.end() }
    }
    #else
    func testAnOpenPickerSheetHoldsTheNewerCopyUntilItCloses() async throws {
        let remote = Remote(try fixtureData())
        let vm = try await openSession(remote)
        defer { vm.lock() }
        let options = PendingMove.entry(try XCTUnwrap(vm.currentRootGroup?.allEntries.first).id).destinationOptions(viewModel: vm)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(
            rootView: MoveToGroupPickerView(options: options) { _ in }.defersCloudUpdate(vm))
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        try await assertHeldUntilClosed(vm, remote) { window.rootViewController = UIViewController() }
    }
    #endif

    // MARK: - Helpers

    private func assertHeldUntilClosed(_ vm: DatabaseViewModel, _ remote: Remote, close: () -> Void) async throws {
        let before = try XCTUnwrap(vm.rootGroup)
        remote.replace(with: try variant { $0.entries.append(KPEntry(title: "Added elsewhere")) })
        await vm.refreshSharedDatabaseCacheIfPossible()?.value
        XCTAssertTrue(vm.rootGroup === before)
        XCTAssertEqual(vm.cloudUpdateHold, .editing)

        close()

        try await waitUntil { vm.appliedCloudUpdate != nil }
        XCTAssertTrue(vm.currentRootGroup?.allEntries.contains { $0.title == "Added elsewhere" } == true)
    }

    private func fixtureData() throws -> Data {
        try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
    }

    private func makeReference(policy: CloudSyncPolicy = .onOpen) throws -> DatabaseReference {
        let file = CloudFile(id: "/Vaults/open.kdbx", name: "open.kdbx", path: "/Vaults/open.kdbx",
                             isFolder: false, modifiedDate: Date(timeIntervalSince1970: 100), size: 128)
        var reference = try DatabaseListStore.addCloud(
            provider: CloudProviderKind.dropbox.rawValue, accountId: "acct-1", file: file)
        reference.cloudSyncPolicy = policy
        DatabaseListStore.testUpsert(reference)
        return reference
    }

    private func openSession(_ remote: Remote, policy: CloudSyncPolicy = .onOpen) async throws -> DatabaseViewModel {
        let vm = DatabaseViewModel(databaseReference: try makeReference(policy: policy), cloudSyncOperation: remote.operation)
        await vm.unlock(password: password)
        XCTAssertEqual(vm.state, .unlocked)
        return vm
    }

    /// The fixture as another device would have saved it.
    private func variant(compositeKey: SymmetricKey? = nil, _ change: (KPGroup) -> Void) throws -> Data {
        let key = try KDBXTestFixture.test.compositeKey(in: Bundle(for: Self.self))
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: fixtureData(), compositeKey: key, sessionKey: sessionKey)
        let root = parsed.rootGroup
        change(TestDatabaseSupport.visibleRootGroupID(in: root) == root.id ? root : root.groups[0])
        return try KDBXWriter.write(rootGroup: root, meta: parsed.meta, compositeKey: compositeKey ?? key,
            header: parsed.header, sessionKey: sessionKey, kdfPolicy: .mainApp)
    }

    private static func edit(_ id: UUID, in group: KPGroup, _ change: (inout KPEntry) -> Void) {
        for index in group.entries.indices where group.entries[index].id == id {
            change(&group.entries[index])
            group.entries[index].lastModificationTime = Date(timeIntervalSince1970: 2_000_000_000)
        }
        for child in group.groups { edit(id, in: child, change) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where condition() == false {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Timed out waiting for the condition")
    }
}

/// The cloud file. Like the real coordinator, a check stores what it downloads in the shared cache.
private final class Remote: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data
    private var served: Data?
    private var failure: CloudSyncResolution.Status?
    private var calls = 0

    init(_ bytes: Data) { stored = bytes }

    var bytes: Data { lock.withLock { stored } }
    var callCount: Int { lock.withLock { calls } }
    func replace(with data: Data) { lock.withLock { stored = data } }
    func fail(with status: CloudSyncResolution.Status) { lock.withLock { failure = status } }

    var operation: DatabaseViewModel.CloudSyncOperation {
        { reference, _ in
            let (data, status) = self.lock.withLock { () -> (Data, CloudSyncResolution.Status) in
                self.calls += 1
                if let failure = self.failure { return (self.stored, failure) }
                let isNew = self.served != self.stored
                self.served = self.stored
                return (self.stored, isNew ? .downloaded : .current)
            }
            if status == .downloaded { try DatabaseListStore.cacheDatabaseCopy(data, for: reference) }
            return CloudSyncResolution(reference: reference, localURL: DatabaseListStore.cacheLocation(for: reference),
                                       data: data, status: status)
        }
    }
}
