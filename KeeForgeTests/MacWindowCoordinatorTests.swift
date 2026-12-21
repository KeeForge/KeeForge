#if os(macOS)
import AppKit
import XCTest
@testable import KeeForge

/// Window effects go through a recording presenter: nothing is shown,
/// `persistsLayout: false` keeps split state out of the host app's defaults, and
/// the restoration record lives in a throwaway defaults suite.
@MainActor
final class MacWindowCoordinatorTests: XCTestCase {
    @MainActor
    private final class Presenter: MacWindowPresenting {
        var shown: [NSWindow] = []
        var closeRequests: [NSWindow] = []
        func show(_ window: NSWindow) { shown.append(window) }
        func requestClose(_ window: NSWindow) { closeRequests.append(window) }
    }

    @MainActor
    private final class Focus {
        var key: NSWindow?
        var main: NSWindow?
    }

    @MainActor
    private final class Counter {
        var value = 0
    }

    /// Answers quit prompts in order; an unexpected extra prompt cancels.
    @MainActor
    private final class PromptScript {
        var choices: [MacWindowCloseGuard.Choice] = []
        var windows: [NSWindow?] = []
        /// Runs while the prompt is up, before it answers.
        var whilePrompting: ((NSWindow?) -> Void)?
        func next(_ window: NSWindow?) -> MacWindowCloseGuard.Choice {
            windows.append(window)
            whilePrompting?(window)
            return choices.isEmpty ? .cancel : choices.removeFirst()
        }
    }

    /// Answers Remove from List alerts in order; no answer cancels.
    @MainActor
    private final class RemovalScript {
        var answers: [Bool] = []
        var asked: [(kind: MacRemoveFromListAlert.Kind, databaseID: UUID, window: NSWindow)] = []
        /// Runs while the alert is up, before it answers.
        var whileAsking: (() -> Void)?
        func present(_ kind: MacRemoveFromListAlert.Kind, _ reference: DatabaseReference, _ window: NSWindow,
                     _ completion: @MainActor (Bool) -> Void) {
            asked.append((kind, reference.id, window))
            whileAsking?()
            completion(answers.isEmpty ? false : answers.removeFirst())
        }
    }

    private static let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)

    private var presenter: Presenter!
    private var focus: Focus!
    private var center: NotificationCenter!
    private var list: DatabaseListViewModel!
    private var store: DatabaseSessionStore!
    private var registry: MacDatabaseWindowRegistry!
    private var quickAccess: MacQuickAccessController!
    private var coordinator: MacWindowCoordinator!
    private var prepared: [NSWindow] = []
    private var references: [DatabaseReference] = []
    private var fileURLs: [URL] = []
    private var restorationSuite = ""
    private var restorationDefaults: UserDefaults!
    private var restoration: MacWindowRestorationStore!
    private var prompts: PromptScript!
    private var removals: RemovalScript!

    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        fileURLs = try (0..<3).map { try temporaryCopyOfFixture(named: "coordinator-\($0).kdbx") }
        references = try fileURLs.map { try DatabaseListStore.add(url: $0) }
        presenter = Presenter()
        focus = Focus()
        center = NotificationCenter()
        prepared = []
        list = DatabaseListViewModel()
        list.reload()
        store = DatabaseSessionStore(makeSession: {
            DatabaseViewModel(databaseReference: $0,
                quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false })
        })
        store.installListHooks(on: list)
        registry = MacDatabaseWindowRegistry(sessionStore: store)
        quickAccess = MacQuickAccessController(presenter: QuickSearchPresenterStub(), hotKey: HotKeyStub())
        let focus = self.focus!
        removals = RemovalScript()
        let removals = self.removals!
        coordinator = MacWindowCoordinator(listViewModel: list, sessionStore: store, registry: registry,
            quickAccess: quickAccess, presenter: presenter,
            keyWindow: { focus.key }, mainWindow: { focus.main },
            prepareWindow: { [weak self] in self?.prepared.append($0) },
            persistsLayout: false, removalPrompt: { removals.present($0, $1, $2, $3) },
            notificationCenter: center, deferredPresentationDelay: .zero)
        restorationSuite = "MacWindowCoordinatorTests.\(UUID())"
        restorationDefaults = try XCTUnwrap(UserDefaults(suiteName: restorationSuite))
        restoration = MacWindowRestorationStore(defaults: restorationDefaults)
        prompts = PromptScript()
    }

    override func tearDown() async throws {
        for controller in coordinator.databaseWindows.values {
            controller.session.lockRequest(force: true)
            controller.window?.close()
        }
        coordinator.databasesWindow?.close()
        coordinator = nil
        restorationDefaults.removePersistentDomain(forName: restorationSuite)
        restorationDefaults = nil
        restoration = nil
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        try await super.tearDown()
    }

    // MARK: - Opening

    func testCreatedDatabaseOpensUnlockedInItsOwnWindow() async throws {
        start()
        let form = DatabaseCreationViewModel()
        form.databaseName = "Created"
        form.password = "creation password"
        form.confirmPassword = form.password
        let directory = fileURLs[0].deletingLastPathComponent()
        let result = await form.createLocal { directory.appendingPathComponent($0) }
        let created = try XCTUnwrap(result)
        coordinator.openCreated(created)
        let controller = try XCTUnwrap(coordinator.databaseWindows[created.reference.id])
        XCTAssertEqual(controller.session.state, .unlocked)
        XCTAssertEqual(controller.session.rootGroup?.groups.first?.name, "Created")
        XCTAssertTrue(store.session(for: created.reference.id) === controller.session)
        XCTAssertTrue(presenter.shown.last === controller.window)
    }

    func testOpeningSeveralDatabasesKeepsEachSessionAndADuplicateOpenFrontsTheSameWindow() async throws {
        start()
        XCTAssertTrue(presenter.shown.last === coordinator.databasesWindow, "No database window: Databases shows")
        XCTAssertEqual(coordinator.databasesWindow?.isExcludedFromWindowsMenu, true, "Window > Databases is its only Window-menu entry")
        let (a, b, c) = (references[0], references[1], references[2])
        coordinator.open(a)
        let controllerA = try XCTUnwrap(coordinator.databaseWindows[a.id])
        let windowA = try XCTUnwrap(controllerA.window)
        XCTAssertTrue(presenter.shown.last === windowA)
        XCTAssertTrue(prepared.contains { $0 === windowA }, "Capture policy applies before the window is shown")
        XCTAssertTrue(registry.session(for: windowA) === controllerA.session)
        XCTAssertTrue(store.session(for: a.id) === controllerA.session)
        await controllerA.session.unlock(password: "testpassword123")
        let rootA = try XCTUnwrap(controllerA.session.rootGroup)
        try controllerA.session.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: rootA),
            draft: EntryDraftPayload(title: "Unsaved in A")))

        coordinator.open(b)
        let controllerB = try XCTUnwrap(coordinator.databaseWindows[b.id])
        XCTAssertTrue(presenter.shown.last === controllerB.window)
        XCTAssertEqual(controllerA.session.state, .unlocked, "Opening B never locks A")
        XCTAssertTrue(controllerA.session.isDirty)
        XCTAssertTrue(store.session(for: a.id) === controllerA.session)
        XCTAssertFalse(controllerA.session === controllerB.session)

        let shownBefore = presenter.shown.count
        coordinator.open(a)
        XCTAssertTrue(coordinator.databaseWindows[a.id] === controllerA)
        XCTAssertEqual(coordinator.databaseWindows.count, 2)
        XCTAssertEqual(presenter.shown.count, shownBefore + 1)
        XCTAssertTrue(presenter.shown.last === windowA)

        XCTAssertEqual(coordinator.launcher.openAction(for: a), .front)
        XCTAssertEqual(coordinator.launcher.openAction(for: c), .open)
        coordinator.launcher.selectedDatabaseID = c.id
        coordinator.launcher.openSelection()
        XCTAssertNotNil(coordinator.databaseWindows[c.id])
        XCTAssertEqual(coordinator.databaseWindows.count, 3)
    }

    func testOpenAndNewDatabaseStayAvailableWhileAnotherDatabaseSaves() async throws {
        let gate = SaveGate()
        let session = store.adopt(DatabaseViewModel(
            databaseReference: references[0],
            localSaveOperation: { _, _, _, _, _, _, _ in
                await gate.signalStarted()
                await gate.waitUntilOpen()
                return .saved(newSHA512: Data("saved".utf8))
            },
            quickUnlockKeyPersistOperation: { _, _, _ in false },
            storedKeyPresenceCheck: { _ in false }
        ))
        defer { Task { await gate.open() } }
        start()
        coordinator.open(references[0])
        XCTAssertTrue(coordinator.databaseWindows[references[0].id]?.session === session)
        await session.unlock(password: "testpassword123")
        let root = try XCTUnwrap(session.rootGroup)
        try session.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: root),
            draft: EntryDraftPayload(title: "Saving")))
        let save = Task { await session.saveHandlingError() }
        await gate.waitUntilStarted()
        XCTAssertTrue(session.isSaving)

        XCTAssertTrue(coordinator.launcher.canCreateDatabase)
        XCTAssertEqual(coordinator.launcher.openAction(for: references[1]), .open)
        coordinator.launcher.open(references[1])
        XCTAssertNotNil(coordinator.databaseWindows[references[1].id])
        coordinator.launcher.requestNewDatabase()
        XCTAssertEqual(coordinator.launcher.sheet, .newDatabase)
        coordinator.launcher.sheet = nil

        let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        for selector in ["openDatabase:", "newDatabase:"] {
            XCTAssertTrue(delegate.validateMenuItem(item(selector)), selector)
        }
        await gate.open()
        await save.value
    }

    // MARK: - Unlock form key file

    func testKeyFilePickedOnTheUnlockFormIsRememberedOnlyOnceItUnlocks() async throws {
        let (databaseURL, keyFileURL) = try temporaryKeyFileDatabase()
        let reference = try DatabaseListStore.add(url: databaseURL)
        list.reload()
        start()
        coordinator.open(reference)
        let controller = try XCTUnwrap(coordinator.databaseWindows[reference.id])
        let form = controller.unlockForm
        await form.useKeyFile(at: keyFileURL)
        XCTAssertEqual(form.keyLine, .picked("demo-keyfile.key"))

        form.password = "wrong password"
        await form.submit()
        XCTAssertNotEqual(controller.session.state, .unlocked)
        XCTAssertNil(try storedReference(reference.id).keyFileBookmarkData, "A failed attempt saves nothing")

        form.password = "demo"
        await form.submit()
        XCTAssertEqual(controller.session.state, .unlocked)
        let stored = try storedReference(reference.id)
        XCTAssertEqual(stored.keyFileFilename, "demo-keyfile.key")
        XCTAssertEqual(DatabaseListStore.resolveKeyFileURL(for: stored)?.resolvingSymlinksInPath(),
                       keyFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(controller.session.keyFileAssociation, MacKeyFileAssociation(reference: stored))

        // What a later launch's unlock form reads for this database.
        let relaunched = DatabaseViewModel(databaseReference: stored)
        let associated = await relaunched.loadAssociatedKeyFile()
        XCTAssertEqual(associated?.data, try Data(contentsOf: keyFileURL))
        XCTAssertEqual(associated?.filename, "demo-keyfile.key")
    }

    func testAKeyFileRememberedLateNeverReplacesARekeySinceTheUnlock() async throws {
        let (databaseURL, keyFileURL) = try temporaryKeyFileDatabase()
        let reference = try DatabaseListStore.add(url: databaseURL)
        list.reload()
        start()
        coordinator.open(reference)
        let controller = try XCTUnwrap(coordinator.databaseWindows[reference.id])
        let unlockedReference = controller.session.databaseReference
        let didUnlock = await controller.session.unlock(password: "demo", keyFileData: try Data(contentsOf: keyFileURL))
        XCTAssertTrue(didUnlock)
        try await controller.session.changeMasterKey(newPassword: "rekeyed without a key file", newKeyFileData: nil,
            newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        list.reload()
        let rekeyed = try storedReference(reference.id)

        await controller.rememberKeyFile(keyFileURL, unlockedReference)

        let stored = try storedReference(reference.id)
        XCTAssertNil(stored.keyFileBookmarkData, "The removed key file must not come back")
        XCTAssertNil(stored.keyFileFilename)
        XCTAssertEqual(stored.lastMasterKeyChangeAt, rekeyed.lastMasterKeyChangeAt)
    }

    func testAKeyFileRememberedLateNeverReplacesANewerSetKeyFile() async throws {
        let (databaseURL, keyFileURL) = try temporaryKeyFileDatabase()
        let otherKeyFileURL = keyFileURL.deletingLastPathComponent().appendingPathComponent("chosen-later.key")
        try FileManager.default.copyItem(at: keyFileURL, to: otherKeyFileURL)
        let reference = try DatabaseListStore.add(url: databaseURL)
        list.reload()
        start()
        coordinator.open(reference)
        let controller = try XCTUnwrap(coordinator.databaseWindows[reference.id])
        let unlockedReference = controller.session.databaseReference
        try await list.setKeyFile(url: otherKeyFileURL, for: reference)

        await controller.rememberKeyFile(keyFileURL, unlockedReference)

        XCTAssertEqual(try storedReference(reference.id).keyFileFilename, "chosen-later.key")
    }

    // MARK: - Closing

    func testCommittedCloseRetiresOnlyItsSessionAndReleasesItsController() async throws {
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        weak var released: DatabaseWindowController?
        let sessionA = try XCTUnwrap(coordinator.databaseWindows[references[0].id]?.session)
        let sessionB = try XCTUnwrap(coordinator.databaseWindows[references[1].id]?.session)
        await sessionA.unlock(password: "testpassword123")
        await sessionB.unlock(password: "testpassword123")
        let windowA = try XCTUnwrap(coordinator.databaseWindows[references[0].id]?.window)
        center.post(name: NSWindow.didBecomeKeyNotification, object: windowA)
        XCTAssertEqual(quickAccess.focusedDatabaseID, references[0].id)
        autoreleasepool {
            released = coordinator.databaseWindows[references[0].id]
            windowA.close()
        }
        XCTAssertNil(coordinator.databaseWindows[references[0].id])
        XCTAssertNil(released, "The closed window's controller is released")
        XCTAssertNil(store.session(for: references[0].id))
        XCTAssertEqual(sessionA.state, .locked)
        XCTAssertNil(registry.registration(for: windowA))
        XCTAssertNil(quickAccess.focusedDatabaseID)
        XCTAssertTrue(store.session(for: references[1].id) === sessionB)
        XCTAssertEqual(sessionB.state, .unlocked)
        XCTAssertNotNil(coordinator.databaseWindows[references[1].id])
    }

    func testCancelledCloseKeepsTheWindowAndItsUnsavedSession() async throws {
        start()
        coordinator.open(references[0])
        let controller = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let window = try XCTUnwrap(controller.window)
        let session = controller.session
        await session.unlock(password: "testpassword123")
        let root = try XCTUnwrap(session.rootGroup)
        try session.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: root),
            draft: EntryDraftPayload(title: "Keep me")))
        let prompts = Counter()
        let closes = Counter()
        let closeGuard = MacWindowCloseGuard(registry: registry, prompt: { _, _ in
            prompts.value += 1
            return .cancel
        }, closeWindow: { _ in closes.value += 1 }, notificationCenter: center)
        defer { closeGuard.stop() }

        XCTAssertFalse(closeGuard.windowShouldClose(window))
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(prompts.value, 1)
        XCTAssertEqual(closes.value, 0)
        XCTAssertTrue(coordinator.databaseWindows[references[0].id] === controller)
        XCTAssertTrue(store.session(for: references[0].id) === session)
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(registry.session(for: window) === session)

        controller.closeDatabase(nil)
        XCTAssertTrue(presenter.closeRequests.isEmpty, "Not the command target: Close Database does nothing")
        focus.key = window
        controller.closeDatabase(nil)
        XCTAssertTrue(presenter.closeRequests.last === window, "Close Database goes through the guarded close")
        XCTAssertNotNil(coordinator.databaseWindows[references[0].id])
    }

    /// Removal force-retires the session, so a window holding unsaved work refuses it.
    func testRemovingADatabaseWithUnsavedWorkIsRefusedAndKeepsItsWindowAndSession() async throws {
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let dirty = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let editing = try XCTUnwrap(coordinator.databaseWindows[references[1].id])
        await dirty.session.unlock(password: "testpassword123")
        await editing.session.unlock(password: "testpassword123")
        try makeDirty(dirty.session, title: "Keep me")
        editing.workspacePresentation.beginNewEntry(in: editing.session)
        let editor = try XCTUnwrap(editing.workspacePresentation.entryEditor)
        editor.form.title = "Held by the inline editor"
        editor.coordinator.synchronizeUnsavedChanges()
        XCTAssertTrue(editing.session.hasUnsavedEditor)

        for controller in [dirty, editing] {
            let reference = try XCTUnwrap(references.first { $0.id == controller.databaseID })
            await coordinator.launcher.remove(reference)
            await Task { @MainActor in }.value
            XCTAssertEqual(coordinator.launcher.refusedRemoval?.id, controller.databaseID)
            XCTAssertTrue(coordinator.databaseWindows[controller.databaseID] === controller)
            XCTAssertTrue(store.session(for: controller.databaseID) === controller.session)
            XCTAssertEqual(controller.session.state, .unlocked)
            XCTAssertTrue(list.databases.contains { $0.id == controller.databaseID })
            coordinator.launcher.refusedRemoval = nil
        }
        XCTAssertTrue(dirty.session.isDirty)

        editing.workspacePresentation.closeEntryEditor()
        await coordinator.launcher.remove(references[1])
        try await waitForRemoval(references[1].id)
        XCTAssertNil(coordinator.launcher.refusedRemoval)
        XCTAssertNil(coordinator.databaseWindows[references[1].id], "A clean database is removed with its window")
        XCTAssertFalse(list.databases.contains { $0.id == references[1].id })
    }

    private func waitForRemoval(_ id: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.databaseWindows[id] != nil || list.databases.contains(where: { $0.id == id }) {
            guard ContinuousClock.now < deadline else { return XCTFail("Removal did not finish") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A locked window's recovery page removes through the Databases window's rule and cleanup.
    func testRemoveFromListOnALockedWindowAsksInThatWindowThenRemovesItAndClosesTheWindow() async throws {
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let locked = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let other = try XCTUnwrap(coordinator.databaseWindows[references[1].id])
        let window = try XCTUnwrap(locked.window)
        let removeFromList = try XCTUnwrap(locked.onRemoveFromList)

        removeFromList()
        XCTAssertEqual(removals.asked.map(\.kind), [.confirm])
        XCTAssertTrue(removals.asked.first?.window === window, "Asked in the locked window, not the Databases window")
        XCTAssertTrue(coordinator.databaseWindows[references[0].id] === locked, "Cancel keeps it")
        XCTAssertTrue(list.databases.contains { $0.id == references[0].id })

        removals.answers = [true]
        removeFromList()
        try await waitForRemoval(references[0].id)
        XCTAssertFalse(list.databases.contains { $0.id == references[0].id })
        XCTAssertNil(store.session(for: references[0].id), "Removal retires the session")
        XCTAssertNil(coordinator.databaseWindows[references[0].id], "and closes its window")
        XCTAssertTrue(coordinator.databaseWindows[references[1].id] === other)
        XCTAssertTrue(presenter.shown.last === coordinator.databasesWindow, "The Databases window comes forward")
        XCTAssertNil(coordinator.launcher.refusedRemoval)
    }

    func testRemoveFromListIsRefusedInTheWindowWhileItHoldsUnsavedWork() async throws {
        start()
        coordinator.open(references[0])
        let controller = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let window = try XCTUnwrap(controller.window)
        await controller.session.unlock(password: "testpassword123")

        removals.answers = [true]
        removals.whileAsking = { [weak self] in try? self?.makeDirty(controller.session, title: "Gained meanwhile") }
        coordinator.removeFromList(databaseID: references[0].id)
        XCTAssertEqual(removals.asked.map(\.kind), [.confirm, .refused], "Checked again once confirmed")

        removals.whileAsking = nil
        coordinator.removeFromList(databaseID: references[0].id)
        XCTAssertEqual(removals.asked.map(\.kind), [.confirm, .refused, .refused], "Refused before asking")
        XCTAssertTrue(removals.asked.allSatisfy { $0.window === window })
        XCTAssertNil(coordinator.launcher.refusedRemoval, "The Databases window shows nothing")
        XCTAssertTrue(coordinator.databaseWindows[references[0].id] === controller)
        XCTAssertTrue(store.session(for: references[0].id) === controller.session)
        XCTAssertTrue(controller.session.isDirty)
        XCTAssertTrue(list.databases.contains { $0.id == references[0].id })
    }

    /// Lock All goes through each window's own lock: unsaved work defers to that window's prompt.
    func testLockAllDatabasesLocksEveryUnlockedWindowAndLeavesUnsavedWorkToItsPrompt() async throws {
        start()
        XCTAssertFalse(coordinator.canLockAllDatabases, "Nothing is unlocked")
        for reference in references { coordinator.open(reference) }
        let controllers = try references.map { try XCTUnwrap(coordinator.databaseWindows[$0.id]) }
        let (clean, dirty, locked) = (controllers[0], controllers[1], controllers[2])
        XCTAssertFalse(coordinator.canLockAllDatabases, "Open but locked windows are not counted")
        await clean.session.unlock(password: "testpassword123")
        await dirty.session.unlock(password: "testpassword123")
        try makeDirty(dirty.session, title: "Unsaved")
        XCTAssertTrue(coordinator.canLockAllDatabases)
        XCTAssertEqual(coordinator.launcher.rows.map(\.isUnlocked), [true, true, false], "The launcher shows Open")
        XCTAssertEqual(coordinator.lockState(of: try XCTUnwrap(clean.window)), true)
        XCTAssertEqual(coordinator.lockState(of: try XCTUnwrap(locked.window)), false)
        XCTAssertNil(coordinator.lockState(of: NSWindow()))

        coordinator.lockAllDatabases()
        XCTAssertEqual(clean.session.state, .locked)
        XCTAssertEqual(dirty.session.state, .unlocked, "The draft asks first, as Lock does")
        XCTAssertNotNil(dirty.session.pendingLockRequest)
        XCTAssertTrue(dirty.session.isDirty)
        XCTAssertEqual(locked.session.state, .locked)
        XCTAssertEqual(coordinator.databaseWindows.count, 3, "Locking keeps every window")
        XCTAssertTrue(coordinator.canLockAllDatabases)
        XCTAssertEqual(coordinator.launcher.rows.map(\.isUnlocked), [false, true, false])
    }

    func testLockAllDatabasesCancelsAnOpenStillInProgress() async throws {
        start()
        coordinator.open(references[0])
        let controller = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let opening = Task { await controller.session.unlock(password: "testpassword123") }
        for _ in 0..<100 where controller.session.state != .unlocking { await Task.yield() }
        XCTAssertEqual(controller.session.state, .unlocking)
        XCTAssertTrue(coordinator.canLockAllDatabases)

        coordinator.lockAllDatabases()
        await opening.value

        XCTAssertEqual(controller.session.state, .locked, "The open must not finish unlocked after Lock All")
        XCTAssertFalse(coordinator.canLockAllDatabases)
    }

    func testLauncherRowActionsWriteThroughTheList() async throws {
        start()
        let reference = references[0]
        XCTAssertFalse(reference.isQuickLaunch)
        coordinator.launcher.perform(.quickLaunch(isOn: false), on: reference)
        XCTAssertEqual(list.databases.first { $0.id == reference.id }?.isQuickLaunch, true)
        coordinator.launcher.perform(.readOnly(isOn: false), on: reference)
        XCTAssertEqual(list.databases.first { $0.id == reference.id }?.isReadOnly, true)
        XCTAssertEqual(coordinator.launcher.rows.first?.isQuickLaunch, true)
        XCTAssertEqual(coordinator.launcher.rows.first?.isReadOnly, true)
        XCTAssertEqual(coordinator.launcher.rows.first?.subtitle,
                       "\(reference.filename) · \(String(localized: "On This Mac"))")
    }

    func testSessionRetiredElsewhereTakesItsWindowWithIt() async throws {
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        await list.removeDatabase(references[0])
        await Task { @MainActor in }.value
        XCTAssertNil(coordinator.databaseWindows[references[0].id])
        XCTAssertNotNil(coordinator.databaseWindows[references[1].id])
    }

    // MARK: - Commands

    func testCommandTargetFollowsKeyAndMainDatabaseWindowsAndNeverTheLauncher() async throws {
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let a = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let b = try XCTUnwrap(coordinator.databaseWindows[references[1].id])
        await a.session.unlock(password: "testpassword123")
        await b.session.unlock(password: "testpassword123")
        let newEntry = item("newEntry:")

        focus.key = a.window
        focus.main = a.window
        XCTAssertTrue(coordinator.commandTarget() === a)
        XCTAssertTrue(a.validateMenuItem(newEntry))
        XCTAssertFalse(b.validateMenuItem(newEntry))

        let sheet = CoordinatorSheetWindow()
        sheet.owner = b.window
        focus.key = sheet
        XCTAssertTrue(coordinator.commandTarget() === b)

        focus.key = NSWindow()
        focus.main = b.window
        XCTAssertTrue(coordinator.commandTarget() === b, "Settings key: the main database window")

        focus.key = coordinator.databasesWindow
        XCTAssertNil(coordinator.commandTarget(), "The Databases window disables database commands")
        XCTAssertFalse(a.validateMenuItem(newEntry))
        XCTAssertFalse(b.validateMenuItem(newEntry))
        b.lockDatabase(nil)
        XCTAssertEqual(b.session.state, .unlocked)
    }

    // MARK: - Routing

    func testLaunchPresentationQueuesOpensUntilItIsDismissed() throws {
        let url = fileURLs[1]
        coordinator.handleOpenURL(url)
        XCTAssertTrue(coordinator.databaseWindows.isEmpty, "URLs wait for startup")
        coordinator.start(transitionNotice: true, whatsNewRelease: nil, automaticOpenID: references[0].id)
        XCTAssertEqual(coordinator.routing.launchPresentation, .transitionNotice)
        XCTAssertTrue(presenter.shown.contains { $0 === coordinator.databasesWindow })
        XCTAssertTrue(coordinator.databaseWindows.isEmpty, "Nothing opens behind a launch presentation")
        coordinator.finishLaunchPresentation(.transitionNotice)
        XCTAssertNil(coordinator.routing.launchPresentation)
        XCTAssertNotNil(coordinator.databaseWindows[references[1].id])
        XCTAssertNil(coordinator.databaseWindows[references[0].id], "The notice suppresses the automatic open")
        coordinator.handleOpenURL(url)
        XCTAssertEqual(coordinator.databaseWindows.count, 1, "A repeated URL fronts the open window")
        XCTAssertTrue(presenter.shown.last === coordinator.databaseWindows[references[1].id]?.window)
    }

    func testAutomaticOpenShowsOnlyTheDatabaseAndDockReopenShowsDatabases() {
        coordinator.start(transitionNotice: false, whatsNewRelease: nil, automaticOpenID: references[0].id)
        XCTAssertNotNil(coordinator.databaseWindows[references[0].id])
        XCTAssertNil(coordinator.databasesWindow)
        coordinator.dockReopen(hasVisibleWindows: true)
        XCTAssertNil(coordinator.databasesWindow)
        coordinator.dockReopen(hasVisibleWindows: false)
        XCTAssertTrue(presenter.shown.last === coordinator.databasesWindow)
    }

    func testEnrollmentBindsToTheTargetedWindowOrAsksForADestination() async throws {
        start()
        coordinator.open(references[0])
        let a = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        await a.session.unlock(password: "testpassword123")
        let link = try XCTUnwrap(URL(string: "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&issuer=Example"))

        focus.key = a.window
        coordinator.handleOpenURL(link)
        XCTAssertEqual(coordinator.enrollment.destinationDatabaseID, references[0].id)
        XCTAssertNotNil(coordinator.enrollment.presentedEnrollment)
        XCTAssertFalse(coordinator.launcherHostsEnrollmentAlert)
        coordinator.open(references[2])
        focus.key = nil
        XCTAssertEqual(coordinator.enrollment.destinationDatabaseID, references[0].id, "Focus and unrelated opens never retarget")

        focus.key = coordinator.databasesWindow
        coordinator.handleOpenURL(link)
        XCTAssertNil(coordinator.enrollment.destinationDatabaseID)
        XCTAssertNil(coordinator.enrollment.enrollmentAlert)
        XCTAssertTrue(coordinator.launcher.isChoosingEnrollmentDestination)
        coordinator.open(references[2])
        XCTAssertNil(coordinator.enrollment.destinationDatabaseID, "An unrelated open never binds an unassigned enrollment")
        XCTAssertTrue(coordinator.launcher.isChoosingEnrollmentDestination)
        coordinator.launcher.chooseEnrollmentDestination(references[1].id)
        XCTAssertFalse(coordinator.launcher.isChoosingEnrollmentDestination)
        XCTAssertNotNil(coordinator.databaseWindows[references[1].id])
        XCTAssertEqual(coordinator.enrollment.destinationDatabaseID, references[1].id)
        XCTAssertNil(coordinator.enrollment.presentedEnrollment, "A locked destination waits for unlock")

        coordinator.databaseWindows[references[1].id]?.window?.close()
        XCTAssertNil(coordinator.enrollment.destinationDatabaseID, "Closing the destination discards the link")

        let invalid = try XCTUnwrap(URL(string: "otpauth://totp/Test"))
        coordinator.handleOpenURL(invalid)
        XCTAssertEqual(coordinator.enrollment.enrollmentAlert, .invalidLink)
        XCTAssertTrue(coordinator.launcherHostsEnrollmentAlert)
    }

    // MARK: - Restoration

    func testColdLaunchRestoresTwoDatabasesLockedWithTheirFramesAndTheRecordedFront() throws {
        let (a, b) = (references[0].id, references[1].id)
        let frameA = CGRect(x: 100, y: 120, width: 1100, height: 760)
        let frameB = CGRect(x: 900, y: 300, width: 1200, height: 800)
        record([(a, frameA), (b, frameB)], front: a)
        makeRestoringCoordinator()
        start()

        let windowA = try XCTUnwrap(coordinator.databaseWindows[a]?.window)
        let windowB = try XCTUnwrap(coordinator.databaseWindows[b]?.window)
        XCTAssertEqual(coordinator.databaseWindows.count, 2)
        XCTAssertEqual(windowA.frame, frameA)
        XCTAssertEqual(windowB.frame, frameB)
        XCTAssertEqual(store.session(for: a)?.state, .locked)
        XCTAssertEqual(store.session(for: b)?.state, .locked)
        XCTAssertTrue(presenter.shown.last === windowA, "The recorded front comes back in front")
        XCTAssertNil(coordinator.databasesWindow, "Databases was closed and a database window survived")
        let recorded = try recordedTopology()
        XCTAssertEqual(Set(recorded.databaseWindows.map(\.databaseID)), [a, b])
        XCTAssertEqual(recorded.frontmostDatabaseID, a)
        XCTAssertEqual(recorded.databaseWindows.first { $0.databaseID == b }?.frame, frameB)
        XCTAssertFalse(recorded.databasesWindowOpen)
    }

    func testRestoredWindowsAdmitNoAutomaticUnlockUntilTheUserTurnsToThem() throws {
        let (a, b) = (references[0].id, references[1].id)
        record([(a, frame(0)), (b, frame(1))], front: b)
        makeRestoringCoordinator()
        start()
        let controllerA = try XCTUnwrap(coordinator.databaseWindows[a])
        let controllerB = try XCTUnwrap(coordinator.databaseWindows[b])
        for controller in [controllerA, controllerB] {
            XCTAssertEqual(registry.registration(for: controller.window)?.isRestoring, true)
            XCTAssertFalse(registry.admitsAutomaticUnlock(for: controller.session, in: controller.window))
        }
        center.post(name: NSWindow.didBecomeKeyNotification, object: controllerB.window)
        XCTAssertFalse(registry.admitsAutomaticUnlock(for: controllerB.session, in: controllerB.window),
            "Becoming key during launch is not the user turning to the window")

        coordinator.noteDeliberateFocus(a)
        XCTAssertTrue(registry.admitsAutomaticUnlock(for: controllerA.session, in: controllerA.window))
        XCTAssertFalse(registry.admitsAutomaticUnlock(for: controllerB.session, in: controllerB.window))
        coordinator.launcher.open(references[1])
        XCTAssertTrue(registry.admitsAutomaticUnlock(for: controllerB.session, in: controllerB.window),
            "Opening it again from Databases is deliberate")
        XCTAssertEqual(controllerA.session.state, .locked)
        XCTAssertEqual(controllerB.session.state, .locked)

        coordinator.open(references[2])
        let opened = try XCTUnwrap(coordinator.databaseWindows[references[2].id])
        XCTAssertEqual(registry.registration(for: opened.window)?.isRestoring, false, "Only restored windows wait")
    }

    /// The click that ends a restoration may land in a window that is already
    /// key, which posts no activation: the click itself asks for the attempt.
    func testTurningToAnAlreadyKeyRestoredWindowStartsOneAutomaticUnlockAttempt() async throws {
        let a = references[0].id
        record([(a, frame(0))], front: a)
        makeRestoringCoordinator()
        start()
        let controller = try XCTUnwrap(coordinator.databaseWindows[a])
        let window = try XCTUnwrap(controller.window)
        let attempts = Counter()
        let registry = self.registry!
        let session = controller.session
        let autoUnlock = MacBiometricAutoUnlockController(isEligible: { true }, lockCycleID: { session.lockCycleID },
            isForeground: { registry.admitsAutomaticUnlock(for: session, in: window) },
            gate: MacBiometricAutoUnlockGate(),
            unlock: {
                attempts.value += 1
                return .unlocked
            })
        autoUnlock.startObserving(window: window, centers: .init(app: center, workspace: NotificationCenter(),
            distributed: NotificationCenter()))
        defer { autoUnlock.stopObserving() }
        func settle() async {
            for _ in 0..<20 { await Task.yield() }
            await autoUnlock.latestAttempt?.value
        }
        await settle()
        center.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await settle()
        XCTAssertEqual(attempts.value, 0, "Restoring windows admit no attempt")

        coordinator.noteDeliberateFocus(a)
        await settle()
        XCTAssertEqual(attempts.value, 1)

        coordinator.noteDeliberateFocus(a)
        await settle()
        XCTAssertEqual(attempts.value, 1, "One attempt per lock cycle")
    }

    // MARK: - Browser bridge shell

    /// A browser's reveal or unlock fronts the window but must not choose when its held-back Touch ID prompt appears.
    func testBridgeFrontKeepsTheRestorationHoldUntilTheUserTurnsToTheWindow() throws {
        let (a, b) = (references[0].id, references[1].id)
        record([(a, frame(0)), (b, frame(1))], front: b)
        makeRestoringCoordinator()
        start()
        let controllerA = try XCTUnwrap(coordinator.databaseWindows[a])
        let windowA = try XCTUnwrap(controllerA.window)
        let ended = Counter()
        let token = center.addObserver(forName: MacBiometricAutoUnlockController.restorationEndedNotification,
                                       object: windowA, queue: nil) { _ in MainActor.assumeIsolated { ended.value += 1 } }
        defer { center.removeObserver(token) }
        let shell = MacBrowserBridgeWindowShell(coordinator: coordinator)
        XCTAssertEqual(shell.windowState(of: a), .locked)

        shell.showDatabaseWindow(a)
        XCTAssertTrue(presenter.shown.last === windowA, "The window comes forward")
        XCTAssertEqual(registry.registration(for: windowA)?.isRestoring, true)
        XCTAssertFalse(registry.admitsAutomaticUnlock(for: controllerA.session, in: windowA))
        XCTAssertEqual(ended.value, 0)
        center.post(name: NSWindow.didBecomeKeyNotification, object: windowA)
        XCTAssertFalse(registry.admitsAutomaticUnlock(for: controllerA.session, in: windowA),
                       "Becoming key because the browser fronted it is not deliberate")

        coordinator.noteDeliberateFocus(a)
        XCTAssertEqual(ended.value, 1)
        XCTAssertTrue(registry.admitsAutomaticUnlock(for: controllerA.session, in: windowA))
        XCTAssertTrue(coordinator.showDatabaseWindow(b))
        XCTAssertEqual(registry.registration(for: coordinator.databaseWindows[b]?.window)?.isRestoring, false,
                       "The app's own show stays deliberate")
    }

    /// The real shell and alert queue; only the sheet and the clock are injected.
    func testBridgePairingAlertArmsAllowOnlyAfterTheDelayFromPresentation() throws {
        start()
        var presented: [(alert: NSAlert, answer: @MainActor (NSApplication.ModalResponse) -> Void)] = []
        var scheduled: [(delay: Duration, work: @MainActor () -> Void)] = []
        let shell = MacBrowserBridgeWindowShell(coordinator: coordinator,
            present: { alert, _, completion in presented.append((alert, completion)) },
            schedule: { scheduled.append(($0, $1)) })
        var answers: [Bool] = []
        let content = MacBrowserPairingAlertContent(browserName: "Firefox", code: "123456")

        shell.showPairing(content) { answers.append($0) }
        let first = try XCTUnwrap(presented.last?.alert)
        XCTAssertEqual(first.messageText, content.title)
        XCTAssertFalse(first.buttons[1].isEnabled, "Allow is disabled as the alert appears")
        XCTAssertFalse(first.window.firstResponder === first.buttons[1])
        XCTAssertTrue(first.window.initialFirstResponder === first.buttons[0])
        XCTAssertEqual(scheduled.map(\.delay), [.milliseconds(1500)])
        presented.last?.answer(.alertSecondButtonReturn)
        XCTAssertEqual(answers, [false], "Allow during the disabled window never allows")

        shell.showPairing(content) { answers.append($0) }
        let second = try XCTUnwrap(presented.last?.alert)
        XCTAssertFalse(second === first)
        XCTAssertFalse(second.buttons[1].isEnabled, "A replacing alert starts disabled too")
        scheduled[0].work()
        XCTAssertFalse(second.buttons[1].isEnabled, "The earlier alert's timer arms nothing")
        XCTAssertEqual(scheduled.count, 2)
        scheduled[1].work()
        XCTAssertTrue(second.buttons[1].isEnabled)
        XCTAssertFalse(second.buttons[1].refusesFirstResponder)
        presented.last?.answer(.alertSecondButtonReturn)
        XCTAssertEqual(answers, [false, true])
    }

    func testBridgePairingAlertQueuedBehindAnotherArmsFromItsOwnPresentation() throws {
        start()
        var presented: [(alert: NSAlert, answer: @MainActor (NSApplication.ModalResponse) -> Void)] = []
        var scheduled: [@MainActor () -> Void] = []
        let shell = MacBrowserBridgeWindowShell(coordinator: coordinator,
            present: { alert, _, completion in presented.append((alert, completion)) },
            schedule: { scheduled.append($1) })
        shell.showPairingFailure()
        var answers: [Bool] = []
        shell.showPairing(MacBrowserPairingAlertContent(browserName: "Arc", code: "000111")) { answers.append($0) }
        XCTAssertEqual(presented.count, 1, "The pairing alert waits for the failure alert")
        XCTAssertTrue(scheduled.isEmpty, "No delay runs for an alert that is not shown")
        presented[0].answer(.alertFirstButtonReturn)
        XCTAssertEqual(presented.count, 2)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertFalse(presented[1].alert.buttons[1].isEnabled)
        scheduled[0]()
        presented[1].answer(.alertSecondButtonReturn)
        XCTAssertEqual(answers, [true])
    }

    /// Closing the Databases window drops its alert queue unanswered; a save question must decline at once,
    /// not after the bridge's two-minute timeout.
    func testBridgeSaveAlertDeclinesWhenTheDatabasesWindowClosesWhileShown() throws {
        try assertSaveAlertDeclinesOnWindowClose(queued: false)
    }

    func testBridgeSaveAlertDeclinesWhenTheDatabasesWindowClosesWhileQueued() throws {
        try assertSaveAlertDeclinesOnWindowClose(queued: true)
    }

    private func assertSaveAlertDeclinesOnWindowClose(queued: Bool) throws {
        start()
        var presented: [(alert: NSAlert, answer: @MainActor (NSApplication.ModalResponse) -> Void)] = []
        let shell = MacBrowserBridgeWindowShell(coordinator: coordinator,
            present: { alert, _, completion in presented.append((alert, completion)) },
            schedule: { _, _ in })
        if queued { shell.showPairingFailure() }
        var answers: [UUID?] = []
        let content = MacBrowserSaveAlertContent(.init(destinations: [.init(db: UUID(), dbName: "Personal", groupName: "Logins")],
                                                       title: "example.com", host: "example.com", username: "demo"))
        shell.showSave(content) { answers.append($0) }
        XCTAssertEqual(presented.count, 1, queued ? "The save alert waits behind the failure alert" : "The save alert is shown")
        try XCTUnwrap(coordinator.databasesWindow).close()
        XCTAssertEqual(answers, [nil])
        presented.last?.answer(.alertSecondButtonReturn)
        shell.dismissSave()
        XCTAssertEqual(answers, [nil], "Nothing answers twice")
    }

    func testQueuedURLForARestoredDatabaseFrontsItAndMissingDatabasesAreSkipped() throws {
        let a = references[0].id
        let missing = UUID()
        record([(a, frame(0)), (missing, frame(1))], front: missing)
        makeRestoringCoordinator()
        coordinator.handleOpenURL(fileURLs[0])
        start(automaticOpenID: references[2].id)
        XCTAssertEqual(Array(coordinator.databaseWindows.keys), [a], "No second window and no Quick Launch")
        let window = try XCTUnwrap(coordinator.databaseWindows[a]?.window)
        XCTAssertTrue(presenter.shown.last === window)
        XCTAssertEqual(store.session(for: a)?.state, .locked)
        XCTAssertEqual(try recordedTopology().databaseWindows.map(\.databaseID), [a])
    }

    func testNothingSurvivingShowsDatabasesAndQuickLaunchOnlyRunsWithoutRestoredWindows() throws {
        record([(UUID(), frame(0))], launcher: false, front: nil)
        makeRestoringCoordinator()
        start()
        XCTAssertTrue(coordinator.databaseWindows.isEmpty)
        XCTAssertTrue(presenter.shown.last === coordinator.databasesWindow)
        XCTAssertEqual(try recordedTopology().databasesWindowOpen, true)
    }

    func testQuickLaunchOpensWhenNothingIsRestored() throws {
        record([(UUID(), frame(0))], front: nil)
        makeRestoringCoordinator()
        start(automaticOpenID: references[1].id)
        XCTAssertEqual(Array(coordinator.databaseWindows.keys), [references[1].id])
        XCTAssertNil(coordinator.databasesWindow, "Quick Launch shows only the database")
        XCTAssertEqual(registry.registration(for: coordinator.databaseWindows[references[1].id]?.window)?.isRestoring, false)
    }

    func testQuickLaunchYieldsToARestoredWindow() throws {
        record([(references[0].id, frame(0))], front: references[0].id)
        makeRestoringCoordinator()
        start(automaticOpenID: references[1].id)
        XCTAssertEqual(Array(coordinator.databaseWindows.keys), [references[0].id])
    }

    func testLaunchPresentationDelaysRestorationAndNeverOverwritesTheRecord() throws {
        let a = references[0].id
        record([(a, frame(0))], front: a)
        let saved = restorationDefaults.data(forKey: MacWindowRestorationStore.storageKey)
        makeRestoringCoordinator()
        coordinator.start(transitionNotice: false, whatsNewRelease: WhatsNewRelease(version: "1.0", features: []), automaticOpenID: nil)
        XCTAssertEqual(coordinator.routing.launchPresentation, .whatsNew)
        XCTAssertTrue(coordinator.databaseWindows.isEmpty, "Nothing is restored behind a launch presentation")
        coordinator.databasesWindow?.close()
        coordinator.showDatabasesWindow()
        XCTAssertEqual(restorationDefaults.data(forKey: MacWindowRestorationStore.storageKey), saved)
        coordinator.finishLaunchPresentation(.whatsNew)
        XCTAssertNotNil(coordinator.databaseWindows[a])
        XCTAssertEqual(store.session(for: a)?.state, .locked)
        XCTAssertTrue(try recordedTopology().databasesWindowOpen)
    }

    func testRecordingFollowsOpenFrontChangeMoveResizeMinimizeAndCommittedClose() throws {
        makeRestoringCoordinator()
        start()
        XCTAssertTrue(try recordedTopology().databasesWindowOpen)
        coordinator.open(references[0])
        XCTAssertEqual(try recordedTopology().databaseWindows.map(\.databaseID), [references[0].id])
        coordinator.open(references[1])
        var recorded = try recordedTopology()
        XCTAssertEqual(recorded.databaseWindows.map(\.databaseID), [references[0].id, references[1].id])
        XCTAssertEqual(recorded.frontmostDatabaseID, references[1].id)

        let windowA = try XCTUnwrap(coordinator.databaseWindows[references[0].id]?.window)
        center.post(name: NSWindow.didBecomeKeyNotification, object: windowA)
        XCTAssertEqual(try recordedTopology().frontmostDatabaseID, references[0].id)

        let moved = CGRect(x: 40, y: 60, width: 1300, height: 820)
        windowA.setFrame(moved, display: false)
        center.post(name: NSWindow.didMoveNotification, object: windowA)
        XCTAssertEqual(try recordedTopology().databaseWindows.first { $0.databaseID == references[0].id }?.frame, moved)
        let resized = CGRect(x: 40, y: 60, width: 1400, height: 900)
        windowA.setFrame(resized, display: false)
        center.post(name: NSWindow.didEndLiveResizeNotification, object: windowA)
        XCTAssertEqual(try recordedTopology().databaseWindows.first { $0.databaseID == references[0].id }?.frame, resized)

        // Never ordered on screen, like a minimized window: it is still part of the topology.
        XCTAssertFalse(windowA.isVisible)
        center.post(name: NSWindow.didMiniaturizeNotification, object: windowA)
        XCTAssertEqual(try recordedTopology().databaseWindows.count, 2)

        coordinator.databaseWindows[references[1].id]?.window?.close()
        recorded = try recordedTopology()
        XCTAssertEqual(recorded.databaseWindows.map(\.databaseID), [references[0].id])
        XCTAssertEqual(recorded.frontmostDatabaseID, references[0].id)

        let launcherFrame = try XCTUnwrap(coordinator.databasesWindow?.frame)
        coordinator.databasesWindow?.close()
        XCTAssertFalse(try recordedTopology().databasesWindowOpen)
        windowA.close()
        recorded = try recordedTopology()
        XCTAssertTrue(recorded.databaseWindows.isEmpty, "Zero windows: the app keeps running with nothing to restore")
        XCTAssertNil(recorded.frontmostDatabaseID)
        XCTAssertFalse(recorded.databasesWindowOpen)
        XCTAssertEqual(recorded.databasesWindowFrame, launcherFrame)

        coordinator.dockReopen(hasVisibleWindows: false)
        XCTAssertTrue(presenter.shown.last === coordinator.databasesWindow)
        XCTAssertTrue(try recordedTopology().databasesWindowOpen)
    }

    func testRestoredDatabasesWindowUsesItsRecordedFrame() throws {
        let launcherFrame = CGRect(x: 300, y: 200, width: 820, height: 720)
        restoration.recordTopology(.init(databaseWindows: [], databasesWindowOpen: true,
            databasesWindowFrame: launcherFrame, frontmostDatabaseID: nil))
        makeRestoringCoordinator()
        start()
        XCTAssertEqual(coordinator.databasesWindow?.frame, launcherFrame)
    }

    func testRemovingADatabaseDropsItsSplitGeometryAndItsWindowRecord() async throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let geometryKey = "NSSplitView Subview Frames \(MacWindowRestorationStore.splitViewAutosaveName(for: references[0].id))"
        let otherKey = "NSSplitView Subview Frames \(MacWindowRestorationStore.splitViewAutosaveName(for: references[1].id))"
        restorationDefaults.set(["geometry"], forKey: geometryKey)
        restorationDefaults.set(["other"], forKey: otherKey)
        await list.removeDatabase(references[0])
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
        XCTAssertNil(restorationDefaults.object(forKey: geometryKey))
        XCTAssertEqual(restorationDefaults.stringArray(forKey: otherKey), ["other"])
        XCTAssertEqual(try recordedTopology().databaseWindows.map(\.databaseID), [references[1].id])
        XCTAssertNil(coordinator.databaseWindows[references[0].id])
    }

    // MARK: - Quit

    func testTheQuitPromptSaysQuittingWithTheCloseButtons() {
        for offersSave in [true, false] {
            let quit = MacWindowCloseGuard.makeUnsavedWorkAlert(offersSave: offersSave, quitting: true)
            let close = MacWindowCloseGuard.makeUnsavedWorkAlert(offersSave: offersSave, quitting: false)
            XCTAssertEqual(quit.alert.informativeText, String(
                localized: "Your changes haven’t been saved to this database yet. Quitting locks the database and discards them."))
            XCTAssertEqual(close.alert.informativeText, String(
                localized: "Your changes haven’t been saved to this database yet. Closing this window locks the database and discards them."))
            XCTAssertEqual(quit.alert.messageText, close.alert.messageText)
            XCTAssertEqual(quit.alert.buttons.map(\.title), close.alert.buttons.map(\.title))
            XCTAssertEqual(quit.choices, close.choices)
            XCTAssertEqual(quit.choices, offersSave ? [.save, .cancel, .discard] : [.cancel, .discard])
        }
    }

    func testCleanQuitTerminatesNowAndKeepsThePreQuitTopology() throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let before = try recordedTopology()
        XCTAssertEqual(coordinator.requestTermination { _ in XCTFail("No reply for an immediate quit") }, .terminateNow)
        for controller in coordinator.databaseWindows.values { controller.window?.close() }
        coordinator.databasesWindow?.close()
        XCTAssertEqual(try recordedTopology(), before, "Closes during termination never overwrite the record")
        XCTAssertTrue(prompts.windows.isEmpty)
    }

    func testAQuitRemovesThePlaintextAttachmentPreviewsOnlyOnceItGoesAhead() async throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        let controller = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        await controller.session.unlock(password: "testpassword123")
        let preview = try AttachmentPreviewFileStore.write(Data("plaintext".utf8), suggestedName: "report.txt",
                                                           owner: controller.session.attachmentPreviewOwnerID)
        defer { AttachmentPreviewFileStore.clear(owner: controller.session.attachmentPreviewOwnerID) }
        try makeDirty(controller.session, title: "Unsaved")
        prompts.choices = [.cancel]

        let cancelled = try await terminate()
        XCTAssertEqual(cancelled, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path), "A cancelled quit keeps an open preview")

        prompts.choices = [.discard]
        let settled = try await terminate()
        XCTAssertEqual(settled, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))

        controller.session.lockRequest(force: true)
        let clean = try AttachmentPreviewFileStore.write(Data("plaintext".utf8), suggestedName: "clean.txt",
                                                         owner: controller.session.attachmentPreviewOwnerID)
        XCTAssertEqual(coordinator.requestTermination { _ in XCTFail("No reply for an immediate quit") }, .terminateNow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clean.path), "A clean quit removes them too")
    }

    func testAQuitClearsKeeForgesClipboardCopyOnlyOnceItGoesAhead() async throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        let controller = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        await controller.session.unlock(password: "testpassword123")
        defer { ClipboardService.clearOwnedContents() }
        ClipboardService.copy("COPY-PROBE-QUIT")
        try makeDirty(controller.session, title: "Unsaved")
        prompts.choices = [.cancel]

        let cancelled = try await terminate()
        XCTAssertEqual(cancelled, false)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "COPY-PROBE-QUIT", "A cancelled quit keeps the copy")

        prompts.choices = [.discard]
        let settled = try await terminate()
        XCTAssertEqual(settled, true)
        XCTAssertNil(NSPasteboard.general.string(forType: .string))

        controller.session.lockRequest(force: true)
        ClipboardService.copy("COPY-PROBE-OWNED")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("copied elsewhere", forType: .string)
        XCTAssertEqual(coordinator.requestTermination { _ in XCTFail("No reply for an immediate quit") }, .terminateNow)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "copied elsewhere",
                       "A quit never clears what the user copied after KeeForge")
    }

    func testQuitAsksAnUnsavedEditorAndGoesAheadOnlyOnceItIsSettled() async throws {
        start()
        coordinator.open(references[0])
        let controller = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let session = controller.session
        await session.unlock(password: "testpassword123")
        controller.workspacePresentation.beginNewEntry(in: session)
        let editor = try XCTUnwrap(controller.workspacePresentation.entryEditor)
        editor.form.title = "Held by the inline editor"
        editor.coordinator.synchronizeUnsavedChanges()
        XCTAssertTrue(coordinator.hasUnsavedWork)

        let kept = ReplyBox()
        let keptDone = expectation(description: "kept editing")
        XCTAssertEqual(coordinator.requestTermination { settled in
            kept.value = settled
            keptDone.fulfill()
        }, .terminateLater)
        await Task { @MainActor in }.value
        XCTAssertEqual(session.pendingLockRequest?.reason, .openEditor, "The editor is asked, as for a window close")
        XCTAssertTrue(presenter.shown.last === controller.window)
        await session.continueEditingAfterLockRequest()
        await fulfillment(of: [keptDone], timeout: 30)
        XCTAssertEqual(kept.value, false, "Keep Editing cancels the quit")
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertTrue(session.hasUnsavedEditor)

        let discarded = ReplyBox()
        let discardedDone = expectation(description: "discarded")
        XCTAssertEqual(coordinator.requestTermination { settled in
            discarded.value = settled
            discardedDone.fulfill()
        }, .terminateLater)
        await Task { @MainActor in }.value
        let request = try XCTUnwrap(editor.coordinator.pendingLockRequest)
        editor.discard(resuming: request)
        await fulfillment(of: [discardedDone], timeout: 30)
        XCTAssertEqual(discarded.value, true, "A discarded editor lets the quit go ahead")
        XCTAssertNotEqual(session.state, .unlocked)
    }

    func testCancelledQuitWithTwoDirtyWindowsKeepsEveryWindowSessionAndTheRecord() async throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let a = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let b = try XCTUnwrap(coordinator.databaseWindows[references[1].id])
        await a.session.unlock(password: "testpassword123")
        await b.session.unlock(password: "testpassword123")
        try makeDirty(a.session, title: "Unsaved in A")
        try makeDirty(b.session, title: "Unsaved in B")
        let before = try recordedTopology()
        prompts.choices = [.save, .cancel]

        let reply = try await terminate()
        XCTAssertEqual(reply, false)
        XCTAssertEqual(prompts.windows.count, 2)
        XCTAssertTrue(prompts.windows[0] === b.window, "The front window is asked first")
        XCTAssertTrue(prompts.windows[1] === a.window)
        for controller in [a, b] {
            XCTAssertTrue(coordinator.databaseWindows[controller.databaseID] === controller)
            XCTAssertTrue(store.session(for: controller.databaseID) === controller.session)
            XCTAssertEqual(controller.session.state, .unlocked)
            XCTAssertTrue(controller.session.isDirty, "Save on the first window waits for every answer")
        }
        let after = try recordedTopology()
        XCTAssertEqual(Set(after.databaseWindows.map(\.databaseID)), Set(before.databaseWindows.map(\.databaseID)))

        center.post(name: NSWindow.didBecomeKeyNotification, object: b.window)
        XCTAssertEqual(try recordedTopology().frontmostDatabaseID, b.databaseID, "Recording carries on after a cancelled quit")
    }

    func testSettledQuitSavesThenKeepsThePreQuitTopologyWhileWindowsClose() async throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let a = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let b = try XCTUnwrap(coordinator.databaseWindows[references[1].id])
        await a.session.unlock(password: "testpassword123")
        await b.session.unlock(password: "testpassword123")
        try makeDirty(a.session, title: "Saved on quit")
        try makeDirty(b.session, title: "Discarded on quit")
        prompts.choices = [.discard, .save]

        let reply = try await terminate()
        XCTAssertEqual(reply, true)
        XCTAssertFalse(a.session.isDirty, "Save wrote A")
        XCTAssertNil(a.session.saveError)
        let before = try recordedTopology()
        XCTAssertEqual(before.databaseWindows.map(\.databaseID), [references[1].id, references[0].id],
            "Each prompt fronted its window; the last one asked is in front")
        XCTAssertEqual(before.frontmostDatabaseID, references[0].id)

        for controller in [a, b] {
            controller.session.lockRequest(force: true)
            controller.window?.close()
        }
        coordinator.databasesWindow?.close()
        XCTAssertEqual(try recordedTopology(), before)
    }

    /// A quit prompt holds the session it asks about as a window close does, so
    /// the SSH agent offers none of its keys until the quit ends.
    func testQuitPromptsWithdrawSSHKeysFromAskedSessionsUntilTheQuitIsCancelled() async throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let a = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let b = try XCTUnwrap(coordinator.databaseWindows[references[1].id])
        await a.session.unlock(password: "testpassword123")
        await b.session.unlock(password: "testpassword123")
        try makeDirty(a.session, title: "Unsaved in A")
        try makeDirty(b.session, title: "Unsaved in B")
        var pending: [[Bool]] = []
        prompts.whilePrompting = { _ in pending.append([a.session.isLockPending, b.session.isLockPending]) }
        prompts.choices = [.discard, .cancel]

        let reply = try await terminate()
        XCTAssertEqual(reply, false)
        XCTAssertEqual(pending, [[false, true], [true, true]], "B is asked first and stays held while A is asked")
        XCTAssertFalse(a.session.isLockPending)
        XCTAssertFalse(b.session.isLockPending, "A cancelled quit gives the keys back")
        XCTAssertEqual(a.session.state, .unlocked)
        XCTAssertEqual(b.session.state, .unlocked)
    }

    /// Don't Save answers for the draft as it was; work added to that window
    /// while a later prompt is up still stops the quit.
    func testDontSaveDoesNotCoverWorkAddedWhileALaterPromptIsUp() async throws {
        makeRestoringCoordinator()
        start()
        coordinator.open(references[0])
        coordinator.open(references[1])
        let a = try XCTUnwrap(coordinator.databaseWindows[references[0].id])
        let b = try XCTUnwrap(coordinator.databaseWindows[references[1].id])
        await a.session.unlock(password: "testpassword123")
        await b.session.unlock(password: "testpassword123")
        try makeDirty(a.session, title: "Unsaved in A")
        try makeDirty(b.session, title: "Discarded in B")
        let sessionB = b.session
        prompts.whilePrompting = { [weak self] window in
            guard window === a.window else { return }
            try? self?.makeDirty(sessionB, title: "Added to B after its answer")
        }
        prompts.choices = [.discard, .discard]

        let reply = try await terminate()
        XCTAssertEqual(reply, false)
        XCTAssertEqual(prompts.windows.count, 2)
        XCTAssertTrue(prompts.windows[0] === b.window)
        XCTAssertTrue(b.session.isDirty)
    }

    /// A write in flight holds the quit even after its session locked, and a
    /// failed key or settings change stops the quit with its window in front.
    func testQuitWaitsForASettingsWriteOnALockedSessionAndStopsWhenItFails() async throws {
        let gate = InFlightSaveGate()
        let reference = references[0]
        let session = store.adopt(DatabaseViewModel(databaseReference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in
                await gate.parkFirstCall()
                throw SaveError.saveContextUnavailable
            },
            quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false }))
        defer { Task { await gate.releaseFirstCall() } }
        makeRestoringCoordinator()
        start()
        coordinator.open(reference)
        let controller = try XCTUnwrap(coordinator.databaseWindows[reference.id])
        XCTAssertTrue(controller.session === session)
        await session.unlock(password: "testpassword123")
        let write = Task { try await session.changeEncryptionSettings(cipher: .chacha20, keyDerivation: nil, isCompressed: nil) }
        try await gate.firstCallStarted(for: write)
        session.lockRequest(force: true)
        XCTAssertTrue(coordinator.hasUnsavedWork)
        presenter.shown.removeAll()

        let result = ReplyBox()
        let done = expectation(description: "termination reply")
        XCTAssertEqual(coordinator.requestTermination { settled in
            result.value = settled
            done.fulfill()
        }, .terminateLater)
        await gate.releaseFirstCall()
        await fulfillment(of: [done], timeout: 30)
        _ = try? await write.value

        XCTAssertEqual(result.value, false)
        XCTAssertTrue(presenter.shown.last === controller.window, "The failed change's window comes forward")
        XCTAssertTrue(coordinator.databaseWindows[reference.id] === controller)
        XCTAssertTrue(prompts.windows.isEmpty)
    }

    func testLaunchOptionsOnlyApplyUnderUITesting() {
        let plain = MacWindowLaunchOptions(arguments: ["KeeForge", MacWindowLaunchOptions.databaseWindowSizeArgument, "1440x900"])
        XCTAssertTrue(plain.restoresWindows)
        XCTAssertEqual(plain.databaseWindowContentSize, DatabaseWindow.defaultContentSize)
        let testing = MacWindowLaunchOptions(arguments: ["KeeForge", "-ui-testing", MacWindowLaunchOptions.databaseWindowSizeArgument, "1440x900"])
        XCTAssertFalse(testing.restoresWindows)
        XCTAssertEqual(testing.databaseWindowContentSize, NSSize(width: 1440, height: 900))
        for value in ["wide", "0x900", "1440", "1440x900x2", "infx900"] {
            let options = MacWindowLaunchOptions(arguments: ["-ui-testing", MacWindowLaunchOptions.databaseWindowSizeArgument, value])
            XCTAssertEqual(options.databaseWindowContentSize, DatabaseWindow.defaultContentSize, value)
        }
        XCTAssertEqual(MacWindowLaunchOptions(arguments: ["-ui-testing", MacWindowLaunchOptions.databaseWindowSizeArgument])
            .databaseWindowContentSize, DatabaseWindow.defaultContentSize)
    }

    func testUITestingStartsWithoutRestoredWindowsAndRecordsNothing() throws {
        record([(references[0].id, frame(0))], front: references[0].id)
        let saved = restorationDefaults.data(forKey: MacWindowRestorationStore.storageKey)
        makeRestoringCoordinator(restoresWindows: false, databaseWindowContentSize: NSSize(width: 1440, height: 900))
        start()
        XCTAssertTrue(coordinator.databaseWindows.isEmpty)
        coordinator.open(references[1])
        let window = try XCTUnwrap(coordinator.databaseWindows[references[1].id]?.window)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 1440, height: 900))
        XCTAssertEqual(restorationDefaults.data(forKey: MacWindowRestorationStore.storageKey), saved)
    }

    func testANewDatabaseWindowCascadesFromTheFrontmostOne() throws {
        makeRestoringCoordinator(restoresWindows: false, databaseWindowContentSize: DatabaseWindow.minimumContentSize)
        start()
        coordinator.open(references[0])
        let first = try XCTUnwrap(coordinator.databaseWindows[references[0].id]?.window)
        let firstFrame = first.frame
        // AppKit shrinks a cascaded window to the screen, as on a hosted runner's 1024 x 768 display.
        let visible = try XCTUnwrap(first.screen ?? NSScreen.main).visibleFrame
        try XCTSkipIf(
            visible.width < firstFrame.width + 60 || visible.height < firstFrame.height + 60,
            "The screen is too small to cascade a full-size database window."
        )
        coordinator.open(references[1])
        let second = try XCTUnwrap(coordinator.databaseWindows[references[1].id]?.window)
        XCTAssertEqual(first.frame, firstFrame, "Opening another window never moves this one")
        XCTAssertEqual(second.frame.size, firstFrame.size)
        XCTAssertGreaterThan(second.frame.minX, firstFrame.minX)
        XCTAssertLessThan(second.frame.maxY, firstFrame.maxY)
    }

    func testSystemPresenterAsksTheCloseGuardWhileASheetIsAttached() throws {
        final class Delegate: NSObject, NSWindowDelegate {
            var allows = false
            var asked = 0
            func windowShouldClose(_ sender: NSWindow) -> Bool {
                asked += 1
                return allows
            }
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let delegate = Delegate()
        window.delegate = delegate
        window.orderFront(nil)
        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        defer {
            window.endSheet(sheet)
            window.close()
        }
        XCTAssertNotNil(window.attachedSheet)
        let presenter = MacSystemWindowPresenter()

        presenter.requestClose(window)
        XCTAssertEqual(delegate.asked, 1, "Close Database must reach the guard even though the close button is disabled")
        XCTAssertTrue(window.isVisible, "A held close keeps the window")

        delegate.allows = true
        presenter.requestClose(window)
        XCTAssertEqual(delegate.asked, 2)
        XCTAssertFalse(window.isVisible)
    }

    // MARK: - Helpers

    private func makeRestoringCoordinator(restoresWindows: Bool = true,
                                          databaseWindowContentSize: NSSize = DatabaseWindow.defaultContentSize) {
        let focus = self.focus!
        let prompts = self.prompts!
        let screen = Self.screen
        coordinator = MacWindowCoordinator(listViewModel: list, sessionStore: store, registry: registry,
            quickAccess: quickAccess, presenter: presenter,
            keyWindow: { focus.key }, mainWindow: { focus.main },
            persistsLayout: false, restorationStore: restoration, restoresWindows: restoresWindows,
            screenFrames: { [screen] }, terminationPrompt: { window, _ in prompts.next(window) },
            databaseWindowContentSize: databaseWindowContentSize,
            notificationCenter: center, deferredPresentationDelay: .zero)
    }

    private func record(_ windows: [(UUID, CGRect)], launcher: Bool = false, front: UUID?) {
        restoration.recordTopology(.init(databaseWindows: windows.map { .init(databaseID: $0.0, frame: $0.1) },
            databasesWindowOpen: launcher, databasesWindowFrame: CGRect(x: 200, y: 200, width: 640, height: 700),
            frontmostDatabaseID: front))
    }

    private func recordedTopology() throws -> MacWindowRestorationStore.Topology {
        let data = try XCTUnwrap(restorationDefaults.data(forKey: MacWindowRestorationStore.storageKey))
        return try JSONDecoder().decode(MacWindowRestorationStore.Topology.self, from: data)
    }

    private func frame(_ index: Int) -> CGRect {
        CGRect(x: 100 + CGFloat(index) * 200, y: 100, width: 1100, height: 760)
    }

    private func makeDirty(_ session: DatabaseViewModel, title: String) throws {
        let root = try XCTUnwrap(session.rootGroup)
        try session.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: root),
            draft: EntryDraftPayload(title: title)))
        XCTAssertTrue(session.isDirty)
    }

    private func terminate() async throws -> Bool? {
        let result = ReplyBox()
        let done = expectation(description: "termination reply")
        XCTAssertEqual(coordinator.requestTermination { settled in
            result.value = settled
            done.fulfill()
        }, .terminateLater)
        await fulfillment(of: [done], timeout: 30)
        return result.value
    }

    private func start(automaticOpenID: UUID?) {
        coordinator.start(transitionNotice: false, whatsNewRelease: nil, automaticOpenID: automaticOpenID)
    }

    private func start() {
        coordinator.start(transitionNotice: false, whatsNewRelease: nil, automaticOpenID: nil)
    }

    private func item(_ selector: String) -> NSMenuItem {
        NSMenuItem(title: "", action: NSSelectorFromString(selector), keyEquivalent: "")
    }

    private func storedReference(_ id: UUID) throws -> DatabaseReference {
        try XCTUnwrap(DatabaseListStore.readDatabasesStrict().first { $0.id == id })
    }

    /// `demo-keyfile.kdbx` (password `demo`) and its key file, side by side in a throwaway folder.
    private func temporaryKeyFileDatabase() throws -> (database: URL, keyFile: URL) {
        let bundle = Bundle(for: Self.self)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("demo-keyfile.kdbx")
        let keyFile = directory.appendingPathComponent("demo-keyfile.key")
        try FileManager.default.copyItem(at: TestDatabaseSupport.fixtureURL(named: "demo-keyfile", bundle: bundle), to: database)
        try FileManager.default.copyItem(
            at: TestDatabaseSupport.fixtureURL(named: "demo-keyfile", extension: "key", bundle: bundle), to: keyFile)
        return (database, keyFile)
    }

    private func temporaryCopyOfFixture(named name: String) throws -> URL {
        let source = try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
}

@MainActor
private final class ReplyBox {
    var value: Bool?
}

@MainActor
private final class CoordinatorSheetWindow: NSWindow {
    weak var owner: NSWindow?
    override var sheetParent: NSWindow? { owner }
}

@MainActor
private final class QuickSearchPresenterStub: MacQuickSearchPanelPresenting {
    var isPanelVisible = false
    var onToggleRequested: (() -> Void)?
    var onOpenAppRequested: (() -> Void)?
    var onQuitRequested: (() -> Void)?
    func setStatusItemVisible(_ visible: Bool) {}
    func showPanel() {}
    func hidePanel(restoringPreviousApp: Bool) {}
}

@MainActor
private final class HotKeyStub: MacHotKeyRegistering {
    var onPressed: (() -> Void)?
    func register(_ hotKey: SettingsService.MacHotKey) -> Bool { true }
    func unregister() {}
}
#endif
