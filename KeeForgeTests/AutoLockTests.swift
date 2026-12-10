import XCTest
import KDBXKit
@testable import KeeForge
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import UIKit
#endif

@MainActor
final class AutoLockTests: XCTestCase {
    private let fixturePassword = "testpassword123"
    private let standardDefaultsKeys = [
        "KeeForge.autoLockTimeout",
        "KeeForge.lockOnBackground",
        "KeeForge.macLockPolicy",
        "KeeForge.clipboardTimeout",
    ]
    private let sharedDefaultsKeys = [
        "KeeForge.clipboardTimeout",
    ]
    private var savedStandardDefaults: [String: Any] = [:]
    private var savedSharedDefaults: [String: Any] = [:]
    private var fakePasteboard: FakePasteboard!

    @MainActor
    private final class FakePasteboard {
        var string: String?
        var changeCount = 0

        func write(_ value: String) -> Int {
            string = value
            changeCount += 1
            return changeCount
        }

        func clear() {
            string = nil
            changeCount += 1
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        DatabaseListStore.clearAll()
        SharedVaultStore.clearBookmark()
        savedStandardDefaults = snapshotDefaults(UserDefaults.standard, keys: standardDefaultsKeys)
        savedSharedDefaults = snapshotDefaults(AppGroupContainer.defaults, keys: sharedDefaultsKeys)
        let pasteboard = FakePasteboard()
        fakePasteboard = pasteboard
        #if os(iOS)
        ClipboardService.backend = ClipboardService.Backend(
            setString: { value, _ in pasteboard.write(value) },
            changeCount: { pasteboard.changeCount },
            clear: { pasteboard.clear() }
        )
        #else
        ClipboardService.backend = ClipboardService.Backend(
            setString: { value, _ in pasteboard.write(value) },
            changeCount: { pasteboard.changeCount },
            clear: { pasteboard.clear() }
        )
        #endif
        // The clipboard assertions below race the copy's expiration date, so
        // pin the longest timeout rather than inheriting whatever a previous
        // test left in UserDefaults.
        SettingsService.clipboardTimeout = .oneMinute
    }

    override func tearDown() async throws {
        ClipboardService.clearOwnedContents()
        ClipboardService.backend = .system
        fakePasteboard = nil
        restoreDefaults(UserDefaults.standard, keys: standardDefaultsKeys, snapshot: savedStandardDefaults)
        restoreDefaults(AppGroupContainer.defaults, keys: sharedDefaultsKeys, snapshot: savedSharedDefaults)
        DatabaseListStore.clearAll()
        SharedVaultStore.clearBookmark()
        try await super.tearDown()
    }

    private func snapshotDefaults(_ defaults: UserDefaults, keys: [String]) -> [String: Any] {
        var snapshot: [String: Any] = [:]
        for key in keys {
            if let value = defaults.object(forKey: key) {
                snapshot[key] = value
            }
        }
        return snapshot
    }

    private func restoreDefaults(_ defaults: UserDefaults, keys: [String], snapshot: [String: Any]) {
        for key in keys {
            if let value = snapshot[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private var pasteboardString: String? {
        fakePasteboard.string
    }

    func testLockClearsSessionStateAndPreservesDatabaseReference() async throws {
        let vm = try await makeUnlockedViewModel()
        let reference = vm.databaseReference
        vm.searchText = "test"
        vm.workspace.navigationPath.append(.entry(UUID()))
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNotNil(vm.rootGroup)
        XCTAssertNotNil(vm.compositeKey)
        XCTAssertTrue(vm.hasSavedFile)

        vm.lock()

        XCTAssertEqual(vm.state, .locked)
        XCTAssertNil(vm.rootGroup)
        XCTAssertNil(vm.compositeKey)
        XCTAssertEqual(vm.databaseReference, reference)
        XCTAssertTrue(vm.hasSavedFile)
        XCTAssertEqual(vm.searchText, "")
        XCTAssertTrue(vm.workspace.navigationPath.isEmpty)
    }

    func testInactivityTimerCreatedWithCorrectInterval() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()

        XCTAssertNotNil(vm.inactivityTimer)
        XCTAssertEqual(vm.inactivityTimerInterval ?? 0, 300, accuracy: 0.001)
    }

    func testInactivityTimerThirtySecondsInterval() async throws {
        SettingsService.autoLockTimeout = .thirtySeconds
        let vm = try await makeUnlockedViewModel()

        XCTAssertNotNil(vm.inactivityTimer)
        XCTAssertEqual(vm.inactivityTimerInterval ?? 0, 30, accuracy: 0.001)
    }

    func testInactivityTimerCancelledOnLock() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()
        XCTAssertNotNil(vm.inactivityTimer)

        vm.lock()

        XCTAssertNil(vm.inactivityTimer)
    }

    func testWorkspaceNavigationResetsInactivityOnlyWhileUnlocked() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()
        let previousTimer = try XCTUnwrap(vm.inactivityTimer)

        vm.workspace.navigationPath.append(.entry(UUID()))

        XCTAssertFalse(previousTimer.isValid)
        XCTAssertNotNil(vm.inactivityTimer)
        XCTAssertFalse(vm.inactivityTimer === previousTimer)

        vm.lock()
        vm.workspace.selectedGroupID = UUID()
        XCTAssertNil(vm.inactivityTimer)
        XCTAssertNil(vm.inactivityDeadline)
    }

    func testNeverSettingMeansNoTimer() async throws {
        SettingsService.autoLockTimeout = .never
        let vm = try await makeUnlockedViewModel()

        XCTAssertNil(vm.inactivityTimer)
    }

    #if os(iOS)
    func testImmediatelySettingMeansNoForegroundTimer() async throws {
        SettingsService.autoLockTimeout = .immediately
        let vm = try await makeUnlockedViewModel()

        XCTAssertNil(vm.inactivityTimer)
    }
    #endif

    func testResetInactivityTimerDoesNothingWhenLocked() throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try makeViewModel()

        vm.resetInactivityTimer()

        XCTAssertNil(vm.inactivityTimer)
    }

    func testBackgroundLockEnabledLocksImmediatelyOnBackground() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.lockOnBackground = true
        let vm = try await makeUnlockedViewModel()

        vm.handleSceneDidEnterBackground()

        guard case .locked = vm.state else {
            XCTFail("Expected .locked after backgrounding with background lock enabled")
            return
        }
    }

    func testBackgroundLockEnabledRequiresAuthenticatedResumeForDirtyDraft() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.lockOnBackground = true
        let vm = try await makeUnlockedViewModel()
        try makeDirty(vm)

        vm.handleSceneDidEnterBackground()

        guard case .unlocked = vm.state else {
            XCTFail("Expected the dirty draft to await a resume decision")
            return
        }
        XCTAssertNotNil(vm.draft)
        XCTAssertTrue(vm.pendingLockRequest?.requiresAuthenticationToContinueEditing == true)
    }

#if os(iOS)
    func testIOSTypingExtendsDeadlineButBackgroundAndLockedActivityCannot() async throws {
        SettingsService.autoLockTimeout = .thirtySeconds
        SettingsService.lockOnBackground = false
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try await makeUnlockedViewModel(nowProvider: { clock.now })
        let center = NotificationCenter()
        let window = UIWindow()
        let field = UITextField()
        var active = true
        let observer = IOSUserActivityView(
            onActivity: { vm.resetInactivityTimer() }, notificationCenter: center,
            now: { clock.now }, isActive: { active }
        )
        window.addSubview(observer)
        window.addSubview(field)
        defer { observer.removeFromSuperview() }

        clock.advance(by: 20)
        center.post(name: UITextField.textDidChangeNotification, object: field)
        XCTAssertEqual(vm.inactivityDeadline, Date(timeIntervalSince1970: 1_050))
        vm.handleSceneDidEnterBackground()
        active = false
        clock.advance(by: 20)
        center.post(name: UITextField.textDidChangeNotification, object: field)
        XCTAssertNil(vm.inactivityTimer)
        XCTAssertEqual(vm.inactivityDeadline, Date(timeIntervalSince1970: 1_050))

        clock.advance(by: 11)
        active = true
        vm.handleSceneDidBecomeActive()
        XCTAssertEqual(vm.state, .locked, "Idle time in the background still counts from the last real activity")
        center.post(name: UITextField.textDidChangeNotification, object: field)
        XCTAssertNil(vm.inactivityTimer)
        XCTAssertNil(vm.inactivityDeadline)
    }

    func testBackgroundLockLeavesCopiedValueOnPasteboard() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.lockOnBackground = true
        let vm = try await makeUnlockedViewModel()

        ClipboardService.copy("COPY-PROBE-BACKGROUND")
        vm.handleSceneDidEnterBackground()

        guard case .locked = vm.state else {
            XCTFail("Expected .locked after backgrounding with background lock enabled")
            return
        }
        // Backgrounding is exactly when the user switches away to paste, so the
        // automatic lock must leave the pasteboard intact.
        XCTAssertEqual(pasteboardString, "COPY-PROBE-BACKGROUND")
    }

    /// The background exemption must not outlive the trip it was written for:
    /// once the user is back in KeeForge, an explicit lock still scrubs.
    func testManualLockAfterBackgroundLockStillScrubsCopiedValue() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.lockOnBackground = true
        let vm = try await makeUnlockedViewModel()

        ClipboardService.copy("COPY-PROBE-ROUNDTRIP")
        vm.handleSceneDidEnterBackground()
        XCTAssertEqual(pasteboardString, "COPY-PROBE-ROUNDTRIP")

        await vm.unlock(password: fixturePassword)
        vm.lock(manuallyTriggered: true)

        XCTAssertNil(pasteboardString)
    }
#endif

    func testManualLockScrubsCopiedValueFromPasteboard() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()

        ClipboardService.copy("COPY-PROBE-MANUAL")
        vm.lock(manuallyTriggered: true)

        XCTAssertNil(pasteboardString)
    }

    /// The inactivity timeout fires with the app in the foreground — the user
    /// walked away rather than switched away — so it is not exempt.
    func testInactivityLockScrubsCopiedValueFromPasteboard() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()

        ClipboardService.copy("COPY-PROBE-INACTIVITY")
        try await fireInactivityTimer(of: vm)

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .inactivity(.fiveMinutes))
        XCTAssertNil(pasteboardString)
    }

#if os(macOS)
    /// On the Mac the background entry point is `MacLockMonitor` (screen lock,
    /// screensaver, sleep, user switching), and macOS has neither
    /// `.expirationDate` nor `.localOnly` — so it must never take the iOS
    /// backgrounding exemption.
    func testMacSystemLockScrubsCopiedValueFromPasteboard() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.lockOnBackground = true
        let vm = try await makeUnlockedViewModel()

        ClipboardService.copy("COPY-PROBE-MAC-SYSTEM-LOCK")
        vm.handleSceneDidEnterBackground()

        guard case .locked = vm.state else {
            XCTFail("Expected .locked after a Mac system lock trigger")
            return
        }
        XCTAssertNil(pasteboardString)
    }

    /// Never, which the Settings window's Clipboard Clear Timeout offers,
    /// schedules no clear timer; a lock still scrubs the copy.
    func testMacNeverClipboardTimeoutKeepsCopyUntilLock() async throws {
        XCTAssertTrue(SettingsService.ClipboardTimeout.allCases.contains(.never))
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.clipboardTimeout = .never
        let vm = try await makeUnlockedViewModel()

        ClipboardService.copy("COPY-PROBE-MAC-NEVER")
        XCTAssertFalse(ClipboardService.isClearScheduled)
        XCTAssertEqual(pasteboardString, "COPY-PROBE-MAC-NEVER")

        vm.lock(manuallyTriggered: true)
        XCTAssertFalse(ClipboardService.isClearScheduled)
        XCTAssertNil(pasteboardString)

        await vm.unlock(password: fixturePassword)
        SettingsService.clipboardTimeout = .tenSeconds
        ClipboardService.copy("COPY-PROBE-MAC-TIMED")
        XCTAssertTrue(ClipboardService.isClearScheduled)
        XCTAssertEqual(pasteboardString, "COPY-PROBE-MAC-TIMED")

        vm.lock(manuallyTriggered: true)
        XCTAssertFalse(ClipboardService.isClearScheduled)
        XCTAssertNil(pasteboardString)
    }
#endif

#if os(iOS)
    /// The app and the AutoFill extension both copy through these options, and
    /// the extension has no lock to clear a copy that never expires.
    func testIOSCopiesStayLocalAndExpireUnlessTheTimeoutIsNever() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        for timeout in SettingsService.ClipboardTimeout.allCases {
            let options = ClipboardService.pasteboardOptions(for: timeout, now: now)
            XCTAssertEqual(options[.localOnly] as? Bool, true, "\(timeout)")
            XCTAssertEqual(
                options[.expirationDate] as? Date,
                timeout.seconds.map { now.addingTimeInterval($0) },
                "\(timeout)"
            )
        }
        XCTAssertNil(ClipboardService.pasteboardOptions(for: .never)[.expirationDate])
    }
#endif

    // The lock-on-background switch and its deferred inactivity check are iOS
    // scene-phase behavior. macOS never defers: `handleSceneDidEnterBackground`
    // is reached only from `MacLockMonitor`, which always locks.
#if os(iOS)
    func testBackgroundLockDisabledPreservesVaultAndResumesRemainingTime() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.lockOnBackground = false
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try await makeUnlockedViewModel(nowProvider: { clock.now })

        XCTAssertEqual(vm.inactivityDeadline, clock.now.addingTimeInterval(300))

        vm.handleSceneDidEnterBackground()

        guard case .unlocked = vm.state else {
            XCTFail("Expected .unlocked while backgrounded with background lock disabled")
            return
        }
        XCTAssertNil(vm.inactivityTimer)

        clock.advance(by: 120)
        vm.handleSceneDidBecomeActive()

        guard case .unlocked = vm.state else {
            XCTFail("Expected .unlocked after returning before deadline")
            return
        }
        XCTAssertNotNil(vm.inactivityTimer)
        XCTAssertEqual(vm.inactivityDeadline, Date(timeIntervalSince1970: 1_300))
        XCTAssertEqual(vm.inactivityTimerInterval ?? 0, 180, accuracy: 0.001)
    }

    func testBackgroundLockDisabledNeverKeepsVaultUnlocked() async throws {
        SettingsService.autoLockTimeout = .never
        SettingsService.lockOnBackground = false
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try await makeUnlockedViewModel(nowProvider: { clock.now })

        vm.handleSceneDidEnterBackground()
        clock.advance(by: 600)
        vm.handleSceneDidBecomeActive()

        guard case .unlocked = vm.state else {
            XCTFail("Expected .unlocked with Never timeout and background lock disabled")
            return
        }
        XCTAssertNil(vm.inactivityTimer)
    }

    func testBackgroundLockDisabledImmediatelyLocksOnForegroundReturn() async throws {
        SettingsService.autoLockTimeout = .immediately
        SettingsService.lockOnBackground = false
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try await makeUnlockedViewModel(nowProvider: { clock.now })

        vm.handleSceneDidEnterBackground()
        clock.advance(by: 1)
        vm.handleSceneDidBecomeActive()

        guard case .locked = vm.state else {
            XCTFail("Expected .locked with Immediate timeout after background return")
            return
        }
    }
#endif

    // MARK: - Lock cause

    func testInactivityTimerRecordsTheInactivityCause() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()
        XCTAssertNil(vm.lastLockCause)

        try await fireInactivityTimer(of: vm)

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .inactivity(.fiveMinutes))
    }

    func testManualLockRecordsTheManualCauseAndUnlockClearsIt() async throws {
        let vm = try await makeUnlockedViewModel()

        DatabaseCommands(session: vm).lock()

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .manual)
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNil(vm.lastLockCause)
    }

    func testBackgroundLockRecordsTheBackgroundCause() async throws {
        SettingsService.lockOnBackground = true
        let vm = try await makeUnlockedViewModel()

        vm.handleSceneDidEnterBackground()

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .background)
    }

    func testOtherLocksRecordTheSystemCause() async throws {
        let vm = try await makeUnlockedViewModel()

        vm.lock()

        XCTAssertEqual(vm.lastLockCause, .system)
    }

    func testOnlyAutomaticLocksKeepTheDatabaseSelected() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        SettingsService.lockOnBackground = true
        let vm = try await makeUnlockedViewModel()
        XCTAssertFalse(vm.staysSelectedAfterLock)

        try await fireInactivityTimer(of: vm)
        XCTAssertTrue(vm.staysSelectedAfterLock, "An inactivity lock keeps the unlock page for auto-unlock")

        await vm.unlock(password: fixturePassword)
        vm.handleSceneDidEnterBackground()
        XCTAssertEqual(vm.state, .locked)
        XCTAssertTrue(vm.staysSelectedAfterLock, "A background lock keeps the unlock page for auto-unlock")

        await vm.unlock(password: fixturePassword)
        DatabaseCommands(session: vm).lock()
        XCTAssertFalse(vm.staysSelectedAfterLock, "A manual lock closes the database to the list")

        await vm.unlock(password: fixturePassword)
        vm.lock()
        XCTAssertFalse(vm.staysSelectedAfterLock, "A system lock closes the database to the list")
    }

    func testDeferredInactivityLockKeepsItsCauseThroughSaveAndLock() async throws {
        SettingsService.autoLockTimeout = .oneMinute
        let vm = try await makeUnlockedViewModel(localSaveOperation: { _, _, _, _, _, _, _ in
            .saved(newSHA512: Data("saved".utf8))
        })
        try makeDirty(vm)

        try await fireInactivityTimer(of: vm, expectingLock: false)
        XCTAssertEqual(vm.pendingLockRequest?.reason, .draft)
        XCTAssertEqual(vm.pendingLockRequest?.cause, .inactivity(.oneMinute))
        await vm.saveAndLockAfterLockRequest()

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .inactivity(.oneMinute))
    }

    func testDeferredInactivityLockKeepsItsCauseThroughDiscardAndLock() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()
        try makeDirty(vm)
        try await fireInactivityTimer(of: vm, expectingLock: false)

        // What the Lock and Discard button sends.
        vm.lockRequest(force: true, manuallyTriggered: vm.pendingLockRequest?.manuallyTriggered ?? false)

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .inactivity(.fiveMinutes))
    }

    func testInactivityLockHeldByAnEditorKeepsItsCauseWhenResumed() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()
        let editorID = UUID()
        vm.setEditorHasUnsavedChanges(true, editorID: editorID)
        try await fireInactivityTimer(of: vm, expectingLock: false)
        let request = try XCTUnwrap(vm.pendingLockRequest)
        XCTAssertEqual(request.reason, .openEditor)

        vm.setEditorHasUnsavedChanges(false, editorID: editorID)
        vm.resumeLockRequest(request)

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .inactivity(.fiveMinutes))
    }

    func testManualLockReplacesAPendingInactivityCause() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let vm = try await makeUnlockedViewModel()
        try makeDirty(vm)
        try await fireInactivityTimer(of: vm, expectingLock: false)

        DatabaseCommands(session: vm).lock()
        XCTAssertEqual(vm.pendingLockRequest?.cause, .manual)
        vm.lockRequest(force: true, manuallyTriggered: vm.pendingLockRequest?.manuallyTriggered ?? false)

        XCTAssertEqual(vm.lastLockCause, .manual)
    }

    #if os(macOS)
    func testMacActivationPastTheDeadlineRecordsTheInactivityCause() async throws {
        SettingsService.autoLockTimeout = .oneMinute
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try await makeUnlockedViewModel(nowProvider: { clock.now })

        clock.advance(by: 61)
        vm.handleMacAppDidBecomeActive()

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .inactivity(.oneMinute))
    }
    #endif

    #if os(iOS)
    func testIOSReturnPastTheDeadlineRecordsTheInactivityCause() async throws {
        SettingsService.autoLockTimeout = .thirtySeconds
        SettingsService.lockOnBackground = false
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try await makeUnlockedViewModel(nowProvider: { clock.now })

        vm.handleSceneDidEnterBackground()
        clock.advance(by: 31)
        vm.handleSceneDidBecomeActive()

        XCTAssertEqual(vm.state, .locked)
        XCTAssertEqual(vm.lastLockCause, .inactivity(.thirtySeconds))
    }
    #endif

    /// Fires the scheduled timer now; its block hops to the main actor.
    private func fireInactivityTimer(of vm: DatabaseViewModel, expectingLock: Bool = true) async throws {
        let timer = try XCTUnwrap(vm.inactivityTimer)
        timer.fire()
        for _ in 0..<100 {
            if expectingLock ? vm.state == .locked : vm.pendingLockRequest != nil { return }
            await Task.yield()
        }
        XCTFail("The inactivity timer did not reach the lock request")
    }

    // MARK: - macOS trigger mapping (MacLockMonitor → lock paths)

    #if os(macOS)
    private struct MacTriggerHarness {
        /// The system's authentication UI as the workspace reports it while a
        /// prompt is up, and any other application.
        static let authenticationPrompt = MacLockMonitor.ForegroundApplication(
            processIdentifier: 70_001,
            bundleIdentifier: MacLockMonitor.ForegroundApplication.systemAuthenticationPromptBundleIdentifier,
            bundleURL: URL(fileURLWithPath: "/System/Library/Frameworks/LocalAuthentication.framework/Support/coreautha.bundle")
        )
        static let otherApplication = MacLockMonitor.ForegroundApplication(
            processIdentifier: 70_002,
            bundleIdentifier: "com.apple.finder",
            bundleURL: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        )

        @MainActor
        final class Deadlines {
            private var pending: [@MainActor @Sendable () -> Void] = []

            func schedule(_ work: @escaping @MainActor @Sendable () -> Void) {
                pending.append(work)
            }

            func pass() {
                let due = pending
                pending = []
                for work in due {
                    work()
                }
            }
        }

        let appCenter: NotificationCenter
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let deadlines: Deadlines
        let monitor: MacLockMonitor

        @MainActor
        init(viewModel: DatabaseViewModel, appCenter: NotificationCenter = NotificationCenter()) {
            self.appCenter = appCenter
            let deadlines = Deadlines()
            self.deadlines = deadlines
            monitor = MacLockMonitor(
                notificationCenter: appCenter,
                workspaceNotificationCenter: workspaceCenter,
                distributedNotificationCenter: distributedCenter,
                backgroundLockDelayProvider: { .immediately },
                frontmostApplicationProvider: { Self.authenticationPrompt },
                deadlineScheduler: { _, work in deadlines.schedule(work) }
            )
            monitor.onLockTriggered = { _ in
                viewModel.handleSceneDidEnterBackground()
            }
            monitor.start()
        }
    }

    // MARK: - macOS user-activity idle detection

    /// The Auto-Lock Timeout has to mean idleness, not "time since the selection
    /// last changed" — otherwise typing a long note, whose state lives in
    /// `EntryEditViewModel`, trips the timeout mid-edit.
    func testMacUserActivityForwardsOnceWithinTheThrottle() {
        var clock = Date(timeIntervalSince1970: 1_000)
        var forwarded = 0
        let monitor = MacLockMonitor(
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            distributedNotificationCenter: NotificationCenter(),
            now: { clock },
            activityThrottle: 2
        )
        defer { monitor.stop() }
        let window = NSWindow()
        let registry = MacDatabaseWindowRegistry(sessionStore: DatabaseSessionStore())
        registry.register(window, databaseID: UUID())
        monitor.windowRegistry = registry
        monitor.onUserActivity = { _ in forwarded += 1 }

        monitor.handleUserActivity(in: window)
        XCTAssertEqual(forwarded, 1, "first interaction should forward immediately")

        // A key-repeat or scroll burst inside the throttle window.
        clock = clock.addingTimeInterval(0.5)
        monitor.handleUserActivity(in: window)
        clock = clock.addingTimeInterval(0.5)
        monitor.handleUserActivity(in: window)
        XCTAssertEqual(forwarded, 1, "bursts inside the throttle window must not reschedule the timer")

        clock = clock.addingTimeInterval(2)
        monitor.handleUserActivity(in: window)
        XCTAssertEqual(forwarded, 2, "interaction after the throttle window should forward again")
    }

    /// Activity resets the idle timer; it must never hold a vault open through a
    /// real lock trigger.
    func testMacUserActivityDoesNotPreventScreenLock() async throws {
        SettingsService.macLockPolicy = .screenLockOrSleep
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }
        let window = NSWindow()
        let store = DatabaseSessionStore()
        store.adopt(vm)
        let registry = MacDatabaseWindowRegistry(sessionStore: store)
        registry.register(window, databaseID: vm.databaseReference.id)
        harness.monitor.windowRegistry = registry
        harness.monitor.onUserActivity = { store.resetInactivityTimer(for: $0) }

        harness.monitor.handleUserActivity(in: window)
        harness.distributedCenter.post(name: MacLockMonitor.screenIsLockedNotification, object: nil)

        assertLocked(vm, "Activity must not defeat the screen-lock guarantee")
    }

    func testMacWindowActivityAndActivationPreserveOtherSessionsDeadline() async throws {
        SettingsService.autoLockTimeout = .thirtySeconds
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let first = try await makeUnlockedViewModel(nowProvider: { clock.now })
        let second = try await makeUnlockedViewModel(nowProvider: { clock.now })
        defer { first.lock(); second.lock() }
        let store = DatabaseSessionStore()
        store.adopt(first)
        store.adopt(second)
        store.activeSessionID = second.databaseReference.id
        let registry = MacDatabaseWindowRegistry(sessionStore: store)
        let a = NSWindow()
        let b = NSWindow()
        let sheet = NSWindow()
        a.addChildWindow(sheet, ordered: .above)
        defer { a.removeChildWindow(sheet) }
        registry.register(a, databaseID: first.databaseReference.id)
        registry.register(b, databaseID: second.databaseReference.id)
        let monitor = MacLockMonitor(now: { clock.now })
        defer { monitor.stop() }
        monitor.windowRegistry = registry
        monitor.onUserActivity = { store.resetInactivityTimer(for: $0) }
        clock.now.addTimeInterval(20)
        monitor.handleUserActivity(in: sheet)
        XCTAssertEqual(first.inactivityDeadline, Date(timeIntervalSince1970: 1_050))
        XCTAssertEqual(second.inactivityDeadline, Date(timeIntervalSince1970: 1_030))
        monitor.handleUserActivity(in: NSWindow())
        clock.now.addTimeInterval(5)
        store.handleAppDidBecomeActive()
        XCTAssertEqual(first.inactivityDeadline, Date(timeIntervalSince1970: 1_050))
        XCTAssertEqual(second.inactivityDeadline, Date(timeIntervalSince1970: 1_030))
        clock.now.addTimeInterval(6)
        store.handleAppDidBecomeActive()
        XCTAssertEqual(first.state, .unlocked)
        XCTAssertEqual(second.state, .locked)
    }

    /// An install that kept the old default (no stored value) or chose the
    /// iOS-only Immediately reads as 5 Minutes and gets a real timer.
    func testMacDefaultAndStoredImmediatelyStartTheFiveMinuteTimerAndLock() async throws {
        for stored: String? in [nil, "Immediately"] {
            if let stored {
                UserDefaults.standard.set(stored, forKey: "KeeForge.autoLockTimeout")
            } else {
                UserDefaults.standard.removeObject(forKey: "KeeForge.autoLockTimeout")
            }
            let vm = try await makeUnlockedViewModel()
            defer { vm.lock() }

            XCTAssertNotNil(vm.inactivityTimer, String(describing: stored))
            XCTAssertEqual(vm.inactivityTimerInterval ?? 0, 300, accuracy: 0.001)

            try await fireInactivityTimer(of: vm)

            XCTAssertEqual(vm.lastLockCause, .inactivity(.fiveMinutes), String(describing: stored))
        }
    }

    func testMacActivationLocksADefaultSessionPastItsDeadline() async throws {
        UserDefaults.standard.removeObject(forKey: "KeeForge.autoLockTimeout")
        let clock = MutableNowProvider(now: Date(timeIntervalSince1970: 1_000))
        let vm = try await makeUnlockedViewModel(nowProvider: { clock.now })
        defer { vm.lock() }
        let store = DatabaseSessionStore()
        store.adopt(vm)
        clock.advance(by: 301)

        store.handleAppDidBecomeActive()

        assertLocked(vm, "A Mac session past its default 5-minute deadline locks on activation")
    }

    private func assertLocked(
        _ vm: DatabaseViewModel,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .locked = vm.state else {
            XCTFail(message, file: file, line: line)
            return
        }
    }

    func testMacScreenLockTriggerLocksUnlockedVault() async throws {
        SettingsService.lockOnBackground = true
        SettingsService.macLockPolicy = .screenLockOrSleep
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        harness.distributedCenter.post(name: MacLockMonitor.screenIsLockedNotification, object: nil)

        assertLocked(vm, "Expected .locked after the screen-lock trigger")
    }

    func testMacScreensaverTriggerLocksUnlockedVault() async throws {
        SettingsService.lockOnBackground = true
        SettingsService.macLockPolicy = .screenLockOrSleep
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        harness.distributedCenter.post(name: MacLockMonitor.screensaverDidStartNotification, object: nil)

        assertLocked(vm, "Expected .locked after the screensaver trigger")
    }

    func testMacSleepTriggerLocksUnlockedVault() async throws {
        SettingsService.lockOnBackground = true
        SettingsService.macLockPolicy = .screenLockOrSleep
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        harness.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)

        assertLocked(vm, "Expected .locked after the system-sleep trigger")
    }

    func testMacSessionResignTriggerLocksUnlockedVault() async throws {
        SettingsService.lockOnBackground = true
        SettingsService.macLockPolicy = .screenLockOrSleep
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        harness.workspaceCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)

        assertLocked(vm, "Expected .locked after the session-resign trigger")
    }

    /// `lockOnBackground` is an iOS-only setting that macOS never renders, so
    /// a stale `false` in defaults must not disable the Mac lock guarantee.
    func testMacScreenLockTriggerLocksEvenWithBackgroundLockDisabled() async throws {
        SettingsService.lockOnBackground = false
        SettingsService.macLockPolicy = .screenLockOrSleep
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        harness.distributedCenter.post(name: MacLockMonitor.screenIsLockedNotification, object: nil)

        assertLocked(vm, "Expected .locked after the screen-lock trigger with lockOnBackground off")
    }

    func testMacAppDeactivationDoesNotLockUnderDefaultPolicy() async throws {
        SettingsService.lockOnBackground = true
        SettingsService.macLockPolicy = .screenLockOrSleep
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        harness.appCenter.post(name: NSApplication.didResignActiveNotification, object: nil)

        guard case .unlocked = vm.state else {
            XCTFail("App deactivation must not lock under the default macOS policy")
            return
        }
    }

    func testMacAppDeactivationLocksUnderStrictPolicy() async throws {
        SettingsService.lockOnBackground = true
        SettingsService.macLockPolicy = .appDeactivates
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        harness.appCenter.post(name: NSApplication.didResignActiveNotification, object: nil)

        assertLocked(vm, "Expected .locked after app deactivation under the strict policy")
    }

    /// #203: the system shows the device-owner prompt from its own process, so
    /// asking to reveal a password deactivates the app. Under the strict
    /// policy that locked the vault before the prompt was answered.
    func testMacAuthenticationPromptDoesNotLockUnderStrictPolicy() async throws {
        SettingsService.macLockPolicy = .appDeactivates
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        let request = Self.deactivateBehindAuthenticationPrompt(harness.appCenter)
        defer { BiometricService.endAuthenticationRequest(request) }
        Self.endAuthenticationPrompt(request, harness.appCenter)
        harness.appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        harness.deadlines.pass()

        guard case .unlocked = vm.state else {
            XCTFail("The app's own authentication prompt must not lock the vault")
            return
        }
    }

    /// The prompt is no cover for leaving: another application coming forward
    /// while it is up is what the strict policy locks on.
    func testMacLeavingDuringAuthenticationPromptLocksUnderStrictPolicy() async throws {
        SettingsService.macLockPolicy = .appDeactivates
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        let request = Self.deactivateBehindAuthenticationPrompt(harness.appCenter)
        defer { BiometricService.endAuthenticationRequest(request) }
        harness.monitor.handleApplicationDidActivate(MacTriggerHarness.otherApplication)

        assertLocked(vm, "Expected .locked after another app took over during the prompt")
    }

    /// The hold ends with its prompt: a vault KeeForge does not come back to
    /// is locked, whatever ended the prompt.
    func testMacAuthenticationPromptEndingWithoutReactivationLocksUnderStrictPolicy() async throws {
        SettingsService.macLockPolicy = .appDeactivates
        let vm = try await makeUnlockedViewModel()
        let harness = MacTriggerHarness(viewModel: vm)
        defer { harness.monitor.stop() }

        let request = Self.deactivateBehindAuthenticationPrompt(harness.appCenter)
        defer { BiometricService.endAuthenticationRequest(request) }
        Self.endAuthenticationPrompt(request, harness.appCenter)
        guard case .unlocked = vm.state else {
            XCTFail("The reply can arrive just before the reactivation, so it must not lock by itself")
            return
        }
        harness.deadlines.pass()

        assertLocked(vm, "Expected .locked once the prompt ended and KeeForge was not active again")
    }

    /// A deactivation behind the quick-unlock prompt used to lock too, which
    /// ended the unlock the prompt belonged to.
    func testMacBiometricUnlockPromptDoesNotEndTheUnlockUnderStrictPolicy() async throws {
        SettingsService.macLockPolicy = .appDeactivates
        let appCenter = NotificationCenter()
        let vm = DatabaseViewModel(
            databaseReference: try TestDatabaseSupport.makeReference(for: fixtureURL()),
            biometricCompositeKeyOperation: { [fixturePassword] _, _ in
                await MainActor.run {
                    let request = Self.deactivateBehindAuthenticationPrompt(appCenter)
                    defer { BiometricService.endAuthenticationRequest(request) }
                    Self.endAuthenticationPrompt(request, appCenter)
                    appCenter.post(name: NSApplication.didBecomeActiveNotification, object: nil)
                }
                return QuickUnlockKeys(
                    storedKey: try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil)
                )
            }
        )
        let harness = MacTriggerHarness(viewModel: vm, appCenter: appCenter)
        defer { harness.monitor.stop() }

        let outcome = await vm.unlockWithBiometrics()
        harness.deadlines.pass()

        XCTAssertEqual(outcome, .unlocked)
        guard case .unlocked = vm.state else {
            XCTFail("The unlock prompt must not end its own unlock attempt")
            return
        }
    }

    /// What `BiometricService` and AppKit do around a system prompt: the
    /// request is marked before the prompt takes the foreground from the app.
    /// The harness listens on its own center, so the change the service posts
    /// on the default one is repeated there.
    private static func deactivateBehindAuthenticationPrompt(
        _ appCenter: NotificationCenter
    ) -> BiometricService.AuthenticationRequest {
        let request = BiometricService.beginAuthenticationRequest()
        appCenter.post(name: BiometricService.authenticationInProgressDidChangeNotification, object: nil)
        appCenter.post(name: NSApplication.didResignActiveNotification, object: nil)
        return request
    }

    private static func endAuthenticationPrompt(
        _ request: BiometricService.AuthenticationRequest,
        _ appCenter: NotificationCenter
    ) {
        BiometricService.endAuthenticationRequest(request)
        appCenter.post(name: BiometricService.authenticationInProgressDidChangeNotification, object: nil)
    }
    #endif

    private func makeUnlockedViewModel(
        nowProvider: @escaping @Sendable () -> Date = { .now },
        localSaveOperation: DatabaseViewModel.LocalSaveOperation? = nil
    ) async throws -> DatabaseViewModel {
        let vm = try makeViewModel(nowProvider: nowProvider, localSaveOperation: localSaveOperation)
        await vm.unlock(password: fixturePassword)
        guard case .unlocked = vm.state else {
            XCTFail("Expected an unlocked test session, got \(vm.state): \(String(describing: vm.openFailure))")
            return vm
        }
        return vm
    }

    private func makeViewModel(
        nowProvider: @escaping @Sendable () -> Date = { .now },
        localSaveOperation: DatabaseViewModel.LocalSaveOperation? = nil
    ) throws -> DatabaseViewModel {
        let reference = try TestDatabaseSupport.makeReference(for: fixtureURL())
        guard let localSaveOperation else {
            return DatabaseViewModel(databaseReference: reference, nowProvider: nowProvider)
        }
        return DatabaseViewModel(databaseReference: reference, localSaveOperation: localSaveOperation, nowProvider: nowProvider)
    }

    private func makeDirty(_ viewModel: DatabaseViewModel) throws {
        let rootGroup = try XCTUnwrap(viewModel.rootGroup)
        let sessionKey = try XCTUnwrap(viewModel.sessionKey)
        let cleanDraft = DatabaseDraft(
            rootGroup: rootGroup,
            meta: KPMeta(
                recycleBin: rootGroup.recycleBinUUID.map { .group($0) }
            ),
            sessionKey: sessionKey
        )
        let parentGroupID = TestDatabaseSupport.visibleRootGroupID(in: rootGroup)
        viewModel.draft = try cleanDraft.apply(
            .createEntry(
                parentGroupID: parentGroupID,
                draft: EntryDraftPayload(title: "Unsaved", password: "secret")
            )
        )
    }

    private func fixtureURL() throws -> URL {
        try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: AutoLockTests.self))
    }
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
