import XCTest

/// The release's browser extension check: each browser is set up from KeeForge, paired, and filled with a login,
/// against real folders, the manifest KeeForge writes and the real browser finding it. Unit tests fake the folders,
/// and only a real Mac shows that macOS stops both Brave and KeeForge from creating Chrome's folder (#452). Changes
/// `~/Library/Application Support` and installs nothing itself, so it runs only in a disposable VM, through
/// `scripts/extension-check/run.py`, which lists the browsers, prepares the Mac between these tests and names the
/// browser in `TEST_RUNNER_EXTENSION_CHECK_*`. Never part of CI.
final class MacExtensionReleaseUITests: MacBrowserExtensionTestCase {
    private func setting(_ name: String) throws -> String {
        try XCTUnwrap(ProcessInfo.processInfo.environment["EXTENSION_CHECK_\(name)"], "EXTENSION_CHECK_\(name) is not set")
    }
    private func isOn(_ name: String) -> Bool { ProcessInfo.processInfo.environment["EXTENSION_CHECK_\(name)"] == "1" }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["EXTENSION_CHECK"] == "1", "Runs through scripts/extension-check/run.py")
        try await super.setUp()
    }

    /// Every browser: Set Up, Ready, pair, fill. NEW_FOLDER: its folder is missing and the panel's New Folder creates it.
    func testSetsUpPairsAndFills() throws {
        unlockSuccessfully()
        switchBridgeOnFromClean()
        try setUpBrowser(setting("BROWSER"), button: isOn("UPGRADED") ? "Set Up Again…" : "Set Up…", createsFolder: isOn("NEW_FOLDER"))
        try pairAndFill(try startBrowser())
    }

    /// The folder is there: setting the browser up, again if it already was, takes only Grant Access.
    func testSetsUpWithItsFolderPairsAndFills() throws {
        unlockSuccessfully()
        switchBridgeOnFromClean()
        let remove = try hostButton(setting("BROWSER"), "remove")
        if remove.waitForExistence(timeout: 5) { remove.click() }
        try setUpBrowser(setting("BROWSER"), button: "Set Up…", createsFolder: false)
        try pairAndFill(try startBrowser())
    }

    // MARK: - Browsers that share Chrome's folder

    /// With 1.24.0 as the app: it says Ready, Brave never connects, and its grant stays for the next test.
    func testShippedVersionLeavesAGrantBraveNeverReads() throws {
        unlockSuccessfully()
        switchBridgeOnFromClean()
        try setUpBrowser("brave", button: "Set Up…", createsFolder: false)
        let driver = try startBrowser()
        try call(driver, "clickKey", ["field": "u"])
        XCTAssertNil(try? call(driver, "waitMenu", ["state": "unpaired", "timeout": 15], timeout: 20),
                     "1.24.0 connected in Brave, so this no longer checks the upgrade")
    }

    /// Chrome shares Brave's manifest, so it still connects after Brave is removed.
    func testChromeConnectsAfterBraveIsRemoved() throws {
        unlockSuccessfully()
        switchBridgeOnFromClean()
        let remove = hostButton("brave", "remove")
        XCTAssertTrue(remove.waitForExistence(timeout: 10), "Brave is not set up")
        remove.click()
        XCTAssertTrue(hostButton("brave", "set-up").waitForExistence(timeout: 10), "Brave is still set up")
        XCTAssertTrue(hostButton("chrome", "remove").exists, "Removing Brave removed Chrome's setup")
        try pairAndFill(try startBrowser())
    }

    // MARK: - Steps

    private func hostButton(_ browser: String, _ action: String) -> XCUIElement {
        settingsWindow.buttons["settings.browsers.host.\(browser).\(action)"].firstMatch
    }

    private func setUpBrowser(_ browser: String, button title: String, createsFolder: Bool) throws {
        let button = hostButton(browser, "set-up")
        XCTAssertTrue(button.waitForExistence(timeout: 10), "No set-up button for \(browser)")
        XCTAssertEqual(button.title.isEmpty ? button.label : button.title, title)
        button.click()
        let grant = app.buttons["Grant Access"].firstMatch
        XCTAssertTrue(grant.waitForExistence(timeout: 20), "No folder panel")
        let newFolder = app.buttons["New Folder"].firstMatch
        XCTAssertEqual(newFolder.waitForExistence(timeout: 3), createsFolder, "New Folder in the panel")
        if createsFolder {
            snap("\(browser)-panel-before-new-folder")
            newFolder.click()
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            app.typeKey("a", modifierFlags: .command)
            app.typeText(browser == "firefox" ? "Mozilla\r" : "Chrome\r")
            RunLoop.current.run(until: Date().addingTimeInterval(3))
        }
        snap("\(browser)-panel")
        waitUntilEnabled(grant, timeout: 10)
        grant.click()
        XCTAssertTrue(grant.waitForNonExistence(timeout: 15), "The folder panel stayed open")
        XCTAssertTrue(hostButton(browser, "remove").waitForExistence(timeout: 10), "\(browser) did not become ready")
        snap("\(browser)-set-up")
    }

    /// Brave and Firefox read the manifest where KeeForge put it. Chrome refuses debugging in its own profile, so
    /// the driver copies that manifest into a temporary one.
    private func startBrowser() throws -> E2EDriverProcess {
        // The source tree the tests were built from is not in the VM.
        let script = URL(fileURLWithPath: try setting("TOOLS")).appendingPathComponent(try setting("DRIVER"))
        let driver = try E2EDriverProcess(script: script, arguments: ["--host", try embeddedHostURL().path, "--browser", try setting("EXECUTABLE"),
                                                                      "--installed-manifest", "--extension", try setting("EXTENSION")])
        self.driver = driver
        _ = try XCTUnwrap(driver.waitForEvent("driver-ready", after: 0, timeout: 10) { _ in true }, driver.transcript)
        let started = try call(driver, "start", timeout: 60, "The browser did not start")
        attachText("\(started["product"] ?? "?")", named: "browser")
        try call(driver, "openLogin", timeout: 30, "The login page did not load")
        return driver
    }
}
