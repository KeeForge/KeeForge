#if os(macOS)
import AppKit
import XCTest
@testable import KeeForge

@MainActor
final class SettingsWindowControllerTests: XCTestCase {
    private func makeController() throws -> SettingsWindowController {
        let suite = "SettingsWindowControllerTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let agent = MacSSHAgentController(defaults: defaults, notificationCenter: NotificationCenter())
        let bridgeDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = BrowserPairingStore(defaults: UserDefaults(suiteName: suite)!, keychain: FakeBrowserBridgeKeychain())
        let bridge = MacBrowserBridgeController(defaults: bridgeDefaults, store: store, socketPath: nil)
        return SettingsWindowController(listViewModel: DatabaseListViewModel(), sessionStore: DatabaseSessionStore(),
                                        quickAccess: MacQuickAccessController(), sshAgent: agent,
                                        browserBridge: bridge, browserHosts: FakeBrowserHostInstaller())
    }

    func testToolbarTabOrderIdentifiersDefaultAndWindowTitle() throws {
        let controller = try makeController()
        let tabs = controller.tabs
        XCTAssertEqual(tabs.tabStyle, .toolbar)
        XCTAssertEqual(tabs.tabViewItems.compactMap { $0.identifier as? String }, MacSettingsTab.allCases.map(\.identifier))
        XCTAssertEqual(tabs.tabViewItems.map(\.label), MacSettingsTab.allCases.map(\.title))
        XCTAssertEqual(tabs.tabViewItems.map { $0.viewController?.title }, MacSettingsTab.allCases.map(\.title))
        XCTAssertFalse(try XCTUnwrap(controller.window).canBecomeMain)
        XCTAssertEqual(controller.window?.identifier?.rawValue, "settings")
        XCTAssertEqual(tabs.selectedTabViewItemIndex, 1)
        XCTAssertEqual(controller.window?.title, MacSettingsTab.security.title)
        for tab in MacSettingsTab.allCases {
            let item = try XCTUnwrap(tabs.tabViewItems.first { ($0.identifier as? String) == tab.identifier })
            tabs.tabView.selectTabViewItem(item)
            XCTAssertEqual(controller.window?.title, tab.title)
        }
        controller.close()
    }

    func testEveryTabSharesOneWidthAndIsAsTallAsItsContent() throws {
        let controller = try makeController()
        let window = try XCTUnwrap(controller.window)
        let top = window.frame.maxY
        var heights: [MacSettingsTab: CGFloat] = [:]
        for tab in MacSettingsTab.allCases {
            controller.tabs.select(tab)
            let size = try XCTUnwrap(window.contentView?.frame.size)
            XCTAssertEqual(size.width, MacSettingsLayout.windowWidth, tab.rawValue)
            XCTAssertGreaterThanOrEqual(size.height, MacSettingsLayout.minimumHeight, tab.rawValue)
            XCTAssertLessThanOrEqual(size.height, MacSettingsLayout.maximumHeight, tab.rawValue)
            XCTAssertEqual(window.frame.maxY, top, accuracy: 0.5, "Switching to \(tab.rawValue) moved the title bar")
            heights[tab] = size.height
        }
        XCTAssertLessThan(try XCTUnwrap(heights[.appearance]), try XCTUnwrap(heights[.security]))
        controller.close()
    }

    /// `MacAppAppearance` applies the setting to the whole app; the window pins none of its own.
    func testWindowLeavesTheAppearanceToTheAppSeam() async throws {
        let original = SettingsService.appearanceMode
        defer { SettingsService.appearanceMode = original }
        SettingsService.appearanceMode = .light
        let controller = try makeController()
        XCTAssertNil(controller.window?.appearance)
        controller.tabs.settings.appearanceMode = .dark
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(SettingsService.appearanceMode, .dark, "The setting is written for the seam to read")
        XCTAssertNil(controller.window?.appearance)
        controller.close()
    }

    func testCloseRetainsSelectionAndFreshControllerSelectsSecurity() throws {
        let controller = try makeController()
        controller.tabs.select(.appearance)
        controller.close()
        controller.tabs.viewWillAppear()
        XCTAssertEqual(controller.tabs.selectedTabViewItemIndex, 7)
        XCTAssertEqual(controller.window?.title, MacSettingsTab.appearance.title)
        let fresh = try makeController()
        XCTAssertEqual(fresh.tabs.selectedTabViewItemIndex, 1)
        fresh.close()
    }

    func testCapturePolicyAppliedBeforeShowing() throws {
        let controller = try makeController()
        XCTAssertEqual(controller.window?.sharingType,
                       ScreenProtectionService.windowSharingType(blockCapture: SettingsService.blockScreenCapture))
        XCTAssertFalse(controller.window?.isVisible ?? true)
        controller.close()
    }

    func testPrivacyCoverRecognizesTheSettingsWindow() throws {
        let controller = try makeController()
        XCTAssertTrue(ScreenProtectionService.shouldPrivacyCover(
            windowIdentifier: controller.window?.identifier?.rawValue, hidesInactiveWindows: false))
        controller.close()
    }

    func testNativeConfirmationsOnlyApplyAcceptedActionsAndClearDoesNotRepublish() throws {
        let account = CloudAccount(id: "test-server", displayName: "Test", provider: "webdav")
        var accounts = [account]
        var cleared = 0
        var refreshed = 0
        let settings = AppSettingsViewModel(refreshCredentials: { refreshed += 1 }, clearCredentialStore: { cleared += 1 },
                                            loadCloudAccounts: { accounts }, signOut: { _ in accounts = [] })
        let tabs = MacSettingsTabController(listViewModel: DatabaseListViewModel(), sessionStore: nil,
                                            quickAccess: nil, sshAgent: nil, browserBridge: nil, settings: settings)
        let window = NSWindow(contentViewController: tabs)
        var answer: ((NSApplication.ModalResponse) -> Void)?
        tabs.presentAlert = { alert, parent, completion in
            XCTAssertTrue(parent === window)
            XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
            answer = completion
        }
        tabs.confirmDisconnect(account)
        answer?(.alertSecondButtonReturn)
        XCTAssertEqual(settings.cloudAccounts, [account])
        tabs.confirmDisconnect(account)
        answer?(.alertFirstButtonReturn)
        XCTAssertTrue(settings.cloudAccounts.isEmpty)
        tabs.confirmClearEntries()
        answer?(.alertSecondButtonReturn)
        XCTAssertEqual(cleared, 0)
        tabs.confirmClearEntries()
        answer?(.alertFirstButtonReturn)
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(refreshed, 0)
        window.close()
    }

    /// The Browsers tab's Remove… and Remove All… buttons call these. The alert is gone before its
    /// completion runs, as with a real sheet, so the confirmed removal must not depend on state the dismissal clears.
    func testBrowserRemovalConfirmationsRemoveOnlyAfterTheDestructiveAnswer() async throws {
        let suite = "SettingsWindowControllerTests.browsers.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = FakeBrowserBridgeKeychain()
        let store = BrowserPairingStore(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        func browser(_ name: String, byte: UInt8) -> PairedBrowser {
            let key = Data(repeating: byte, count: 32)
            return PairedBrowser(clientID: BrowserBridgeCrypto.clientID(key), publicKey: key, name: name, pairedAt: Date())
        }
        let brave = browser("Brave", byte: 1), arc = browser("Arc", byte: 2)
        try await store.addOrReplace(brave)
        try await store.addOrReplace(arc)
        let bridge = MacBrowserBridgeController(defaults: defaults, store: store, socketPath: nil)
        defer { bridge.stop() }
        bridge.start()
        let model = MacBrowserBridgeSettingsModel(controller: bridge, installer: FakeBrowserHostInstaller())
        @MainActor final class RowsObserver {
            func watch(
                _ model: MacBrowserBridgeSettingsModel,
                until match: @escaping @MainActor ([MacBrowserBridgeSettingsModel.PairedRow]) -> Bool,
                fulfilled: XCTestExpectation
            ) {
                if match(model.pairedRows) {
                    fulfilled.fulfill()
                    return
                }
                withObservationTracking { _ = model.pairedRows } onChange: {
                    Task { @MainActor in self.watch(model, until: match, fulfilled: fulfilled) }
                }
            }
        }
        let rowsObserver = RowsObserver()
        func awaitRows(_ description: String, _ match: @escaping @MainActor ([MacBrowserBridgeSettingsModel.PairedRow]) -> Bool) async {
            let exp = expectation(description: description)
            rowsObserver.watch(model, until: match, fulfilled: exp)
            await fulfillment(of: [exp], timeout: 5)
        }
        await awaitRows("Loaded") { $0.count == 2 }
        let tabs = MacSettingsTabController(listViewModel: DatabaseListViewModel(), sessionStore: nil,
                                            quickAccess: nil, sshAgent: nil, browserBridge: model)
        let window = NSWindow(contentViewController: tabs)
        defer { window.close() }
        var shown: NSAlert?
        var answer: ((NSApplication.ModalResponse) -> Void)?
        tabs.presentAlert = { alert, parent, completion in
            XCTAssertTrue(parent === window)
            shown = alert
            answer = completion
        }
        let row = try XCTUnwrap(model.pairedRows.first { $0.name == "Brave" })

        tabs.confirmRemoveBrowser(row)
        let alert = try XCTUnwrap(shown)
        XCTAssertEqual(alert.messageText, String(localized: "Remove “\("Brave")”?"))
        XCTAssertEqual(alert.buttons.map(\.title), [String(localized: "Remove"), String(localized: "Cancel")])
        XCTAssertEqual(alert.buttons.first?.accessibilityIdentifier(), "settings.browsers.remove.confirm")
        XCTAssertTrue(alert.buttons.first?.hasDestructiveAction == true)
        await Task.yield()
        var listed = try await store.list()
        XCTAssertEqual(listed.count, 2, "Asking removes nothing")
        try XCTUnwrap(answer)(.alertSecondButtonReturn)
        answer = nil
        await Task.yield()
        listed = try await store.list()
        XCTAssertEqual(listed.count, 2, "Cancel removes nothing")

        tabs.confirmRemoveBrowser(row)
        try XCTUnwrap(answer)(.alertFirstButtonReturn)
        answer = nil
        await awaitRows("The tab's list follows") { $0.map(\.id) == [arc.clientID] }
        listed = try await store.list()
        XCTAssertEqual(listed.map(\.clientID), [arc.clientID])
        XCTAssertFalse(model.removalFailed)

        tabs.confirmRemoveAllBrowsers()
        XCTAssertEqual(shown?.messageText, String(localized: "Remove All Browsers?"))
        try XCTUnwrap(answer)(.alertSecondButtonReturn)
        answer = nil
        await Task.yield()
        XCTAssertEqual(keychain.deletions, 0)
        tabs.confirmRemoveAllBrowsers()
        try XCTUnwrap(answer)(.alertFirstButtonReturn)
        answer = nil
        await awaitRows("All removed") { $0.isEmpty }
        listed = try await store.list()
        XCTAssertTrue(listed.isEmpty)
        XCTAssertEqual(keychain.deletions, 1)
        XCTAssertFalse(model.removalFailed)
    }
}
#endif
