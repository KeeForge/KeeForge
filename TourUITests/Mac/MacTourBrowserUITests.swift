import CryptoKit
import XCTest

/// The extension in a real browser, through the real embedded host, to this app: pair, fill, Option-Down,
/// a verification code, a suggested password and saving a new login. `MacBrowserExtensionUITests` covers
/// locking, the toolbar popup and removal in Chrome.
class MacTourBrowserUITestCase: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [Self.tourFixture] }
    // No owner prompt can be answered here, so unlocking has to count as the authentication.
    override var preferences: [String] { ["-KeeForge.authenticationGracePeriod", "fiveMinutes"] }

    private static let title = "Alpha Login"
    private var driver: E2EDriverProcess?

    override func tearDown() async throws {
        if let driver {
            attach(driver.transcript, named: "driver transcript")
            driver.stop(timeout: 15)
        }
        driver = nil
        try await super.tearDown()
    }

    override func recoverAfterFailedStep() {
        if let png = (try? call("screenshot", ["name": "failure"], timeout: 10))?["png"] as? String, let data = Data(base64Encoded: png) {
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = "browser"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        _ = try? call("closeMenu", timeout: 10)
        super.recoverAfterFailedStep()
    }

    /// Starts `script`, turns the bridge on and pairs the browser. Returns the browser's version.
    func pair(script: String) throws -> String {
        try failIfSystemAlertIsShown()
        let driver = try E2EDriverProcess(script: try browserToolURL(script), arguments: ["--host", try embeddedHostURL().path])
        self.driver = driver
        guard let ready = driver.waitForEvent("driver-ready", after: 0, timeout: 15, { _ in true }) else {
            throw TourFailure("\(script) did not start; is the launcher on this machine up to date? \(driver.transcript)")
        }
        try check(ready["browser"] is String, "the browser is not installed: \(ready["searched"] ?? "")")
        unlockSuccessfully()
        switchBridgeOnFromClean()
        try call("probeHost", timeout: 15)
        let started = try call("start", timeout: 90)
        let page = try call("openLogin", timeout: 40)
        try check(page["buttons"] as? Int == 3, "key buttons in the three fields: \(page)")
        try call("clickKey", ["field": "u"])
        try call("waitMenu", ["state": "unpaired", "timeout": 20], timeout: 25)
        let code = try call("menuPair", timeout: 40)["code"] as? String ?? ""
        try need(pairingCodeElement(), "the pairing alert", timeout: 15)
        let shown = pairingCodeElement().value as? String ?? ""
        try check(shown == Self.grouped(code), "the alert shows \(shown), the browser \(code)")
        let allow = app.buttons["browser-pairing.allow"].firstMatch
        waitUntilEnabled(allow, timeout: 10)
        allow.click()
        try call("waitPaired", ["timeout": 20], timeout: 25)
        return started["product"] as? String ?? "?"
    }

    func fillLogin() throws -> String {
        try openLoginMenu(field: "u")
        try call("menuFill", ["title": Self.title], timeout: 30)
        let fields = try fields()
        try check(fields["u"]?["value"] as? String == "alpha-user", "the user name field holds \(fields["u"] ?? [:])")
        try check(fields["p"]?["sha256"] as? String == Self.sha256("GroupTagAlpha1"), "the password field holds another value")
        try check(fields["c"]?["value"] as? String == "", "the code field was filled too")
        return "user name and password"
    }

    func openWithKeyboard() throws -> String {
        try call("clearFields")
        let opened = try call("keyboardOpen", ["field": "p"], timeout: 25)
        try check(opened["openedByClick"] as? Bool == false, "clicking into the field already opened the menu")
        try call("waitMenu", ["state": "logins", "title": Self.title, "timeout": 20], timeout: 25)
        try call("closeMenu")
        return "opens the menu in the focused field"
    }

    func fillCode() throws -> String {
        try call("clearFields")
        try openLoginMenu(field: "c")
        let before = Date()
        try call("menuFill", ["title": Self.title], timeout: 30)
        let fields = try fields()
        let value = fields["c"]?["value"] as? String ?? ""
        let valid = [before.addingTimeInterval(-30), before, Date(), Date().addingTimeInterval(30)].map(Self.verificationCode)
        try check(valid.contains(value), "\(value) is not a current code")
        try check(fields["u"]?["value"] as? String == "" && fields["p"]?["length"] as? Int == 0, "the login was filled too")
        return "the current code, and nothing else"
    }

    func suggestPassword() throws -> String {
        try call("openLogin", ["page": "inline-signup.html"], timeout: 40)
        try call("clickKey", ["field": "p"])
        try call("menuSuggest", timeout: 40)
        let fields = try fields()
        let length = fields["p"]?["length"] as? Int ?? 0
        try check(length >= 12, "the suggestion has \(length) characters")
        try check(fields["p"]?["sha256"] as? String == fields["c"]?["sha256"] as? String, "the confirmation differs")
        try check(fields["sp"]?["length"] as? Int == 0 && fields["fp"]?["length"] as? Int == 0, "another form was filled")
        return "\(length) characters in both new-password fields"
    }

    /// Continues from `suggestPassword`.
    func saveNewLogin() throws -> String {
        let username = "tour-signup@example.com"
        try call("typeInto", ["field": "e", "text": username], timeout: 30)
        try call("clickButton", ["button": "go", "waitPath": "/login.html"], timeout: 20)
        let save = app.buttons["browser-save.save"].firstMatch
        try need(save, "the app's save alert after signing up", timeout: 25)
        attachScreen("save alert")
        waitUntilEnabled(save, timeout: 10)
        save.click()
        try check(save.waitForNonExistence(timeout: 20), "the save alert stayed")
        try call("openLogin", timeout: 40)
        var offered: [String] = []
        for _ in 0..<8 {
            try call("clickKey", ["field": "u"])
            let rows = try call("waitMenu", ["state": "logins", "timeout": 20], timeout: 25)["rows"] as? [[String: Any]] ?? []
            offered = rows.compactMap { $0["username"] as? String }
            try call("closeMenu")
            if offered.contains(username) { return "saved, and offered on the next sign-in" }
            pause(2)
        }
        throw TourFailure("the menu offers \(offered)")
    }

    // MARK: - Driver

    private func openLoginMenu(field: String) throws {
        try call("clickKey", ["field": field])
        try call("waitMenu", ["state": "logins", "title": Self.title, "timeout": 20], timeout: 25)
    }

    @discardableResult
    private func call(_ command: String, _ parameters: [String: Any] = [:], timeout: TimeInterval = 20) throws -> [String: Any] {
        guard let driver else { throw TourFailure("\(command): the browser is not running") }
        let message = parameters.merging(["cmd": command]) { value, _ in value }
        guard let reply = driver.waitForResult(driver.send(message), timeout: timeout, any: true) else {
            throw TourFailure("\(command): no reply in \(Int(timeout)) s")
        }
        guard reply["done"] as? Bool == true else {
            throw TourFailure("\(command): \(reply["message"] as? String ?? "failed")")
        }
        return reply["result"] as? [String: Any] ?? [:]
    }

    private func fields() throws -> [String: [String: Any]] {
        try call("fields")["fields"] as? [String: [String: Any]] ?? [:]
    }

    private static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// RFC 6238 for the fixture's secret, JBSWY3DPEHPK3PXP.
    private static func verificationCode(at date: Date) -> String {
        let key = SymmetricKey(data: Data([0x48, 0x65, 0x6c, 0x6c, 0x6f, 0x21, 0xde, 0xad, 0xbe, 0xef]))
        let counter = withUnsafeBytes(of: UInt64(date.timeIntervalSince1970 / 30).bigEndian) { Data($0) }
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counter, using: key))
        let offset = Int(mac[19] & 0x0f)
        let number = mac[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7fff_ffff
        return String(format: "%06d", number % 1_000_000)
    }
}

final class MacTourChromeUITests: MacTourBrowserUITestCase {
    func testChrome() {
        var paired = false
        step("ext", "Chrome pairs") {
            let version = try pair(script: "e2e-browser.mjs")
            paired = true
            return version
        }
        guard paired else { return }
        step("ext", "Chrome fills a login from the key button") { try fillLogin() }
        step("ext", "Chrome opens the menu with Option-Down") { try openWithKeyboard() }
        step("ext", "Chrome fills a verification code") { try fillCode() }
        step("ext", "Chrome suggests a strong password") { try suggestPassword() }
        step("ext", "Chrome saves the login after signing up") { try saveNewLogin() }
    }
}

final class MacTourFirefoxUITests: MacTourBrowserUITestCase {
    func testFirefox() {
        var paired = false
        step("ext", "Firefox pairs") {
            let version = try pair(script: "e2e-firefox.mjs")
            paired = true
            return version
        }
        guard paired else { return }
        step("ext", "Firefox fills a login from the key button") { try fillLogin() }
        step("ext", "Firefox opens the menu with Option-Down") { try openWithKeyboard() }
        step("ext", "Firefox fills a verification code") { try fillCode() }
        step("ext", "Firefox suggests a strong password") { try suggestPassword() }
        step("ext", "Firefox saves the login after signing up") { try saveNewLogin() }
    }
}
