import CryptoKit
import XCTest

/// A test that drives the extension in a real browser through `BrowserExtension/tools/e2e-browser.mjs`,
/// with the login of the kitchen-sink fixture.
class MacBrowserExtensionTestCase: MacUITestCase {
    // Under -ui-testing no owner prompt can be answered, and the bridge refuses to release
    // without one. A grace period makes each unlock the authentication, as it is for a user.
    override var extraLaunchArguments: [String] { ["-KeeForge.authenticationGracePeriod", "fiveMinutes"] }

    static let site = "alpha.example.com"
    static let entryTitle = "Alpha Login"
    static let entryUsername = "alpha-user"
    static let entryPassword = "GroupTagAlpha1"

    override var databaseFixtures: [DatabaseFixture] {
        [DatabaseFixture(resourceName: "kitchen-sink", injectedFilename: "kitchen-sink.kdbx")]
    }

    override func configureLaunch(app: XCUIApplication) throws {
        app.launchArguments += ["-KeeForge.blockScreenCapture", "NO"]
    }

    var driver: E2EDriverProcess?

    override func tearDown() async throws {
        if let driver {
            // hasSucceeded is still false while the run has not stopped, so count failures instead.
            if (testRun?.totalFailureCount ?? 0) > 0 {
                if let shot = driver.call(["cmd": "screenshot", "name": "on-failure"], timeout: 10) { attachBrowserShot(shot, named: "browser-on-failure") }
                attachText(driver.transcript, named: "driver-transcript-on-failure")
            }
            driver.stop(timeout: 10)
        }
        driver = nil
        try await super.tearDown()
    }

    // MARK: - Driver

    /// Pairs from the open login page's unpaired menu and fills the fixture login.
    func pairAndFill(_ driver: E2EDriverProcess) throws {
        try call(driver, "clickKey", ["field": "u"])
        try call(driver, "waitMenu", ["state": "unpaired", "timeout": 20], timeout: 25, "The extension did not reach KeeForge")
        let code = try XCTUnwrap(try call(driver, "menuPair", timeout: 40, "Pair did not show a code")["code"] as? String)
        XCTAssertTrue(pairingCodeElement().waitForExistence(timeout: 15), "No pairing alert appeared")
        XCTAssertEqual(pairingCodeElement().value as? String, Self.grouped(code))
        let allow = app.buttons["browser-pairing.allow"].firstMatch
        waitUntilEnabled(allow, timeout: 10)
        allow.click()
        try call(driver, "waitPaired", ["timeout": 20], timeout: 25)
        try call(driver, "waitMenu", ["state": "logins", "title": Self.entryTitle, "timeout": 20], timeout: 25)
        try call(driver, "menuFill", ["title": Self.entryTitle], timeout: 30)
        let filled = try fields(driver)
        XCTAssertEqual(filled["u"]?["value"] as? String, Self.entryUsername, "user-name field")
        XCTAssertEqual(filled["p"]?["sha256"] as? String, Self.sha256(Self.entryPassword), "password field")
    }

    @discardableResult
    func call(_ driver: E2EDriverProcess, _ command: String, _ fields: [String: Any] = [:], timeout: TimeInterval = 20,
                      _ failure: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        var message = fields
        message["cmd"] = command
        let what = failure ?? command
        let reply = try XCTUnwrap(driver.waitForResult(driver.send(message), timeout: timeout, any: true),
                                  "\(what): no reply within \(Int(timeout)) s\n\(driver.transcript)", file: file, line: line)
        guard reply["done"] as? Bool == true else {
            throw NSError(domain: "MacBrowserExtensionTestCase", code: 6, userInfo: [NSLocalizedDescriptionKey:
                "\(what): \(reply["message"] as? String ?? reply["error"] as? String ?? "failed")\n\(driver.transcript)"])
        }
        return reply["result"] as? [String: Any] ?? [:]
    }

    func fields(_ driver: E2EDriverProcess) throws -> [String: [String: Any]] {
        try call(driver, "fields")["fields"] as? [String: [String: Any]] ?? [:]
    }

    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A CDP capture of the login page, menu included; never `screencapture`.
    func attachBrowserShot(_ result: [String: Any], named name: String) {
        guard let base64 = result["png"] as? String, let data = Data(base64Encoded: base64) else { return }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
