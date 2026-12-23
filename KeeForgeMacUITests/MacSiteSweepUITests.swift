import XCTest

/// The app side of the 50-site login sweep (`docs/specs/2026-12-22-extension-site-sweep.md`): the signed app, with the
/// sweep's two databases open, answers `matches` and `credential` for every login origin through its real embedded host,
/// and one live page is filled through the shipped extension. The page sweep's mock host only imitates the app's
/// matching, and unit tests reach neither the signed host nor two unlocked windows.
///
/// Opt-in: skips unless `TEST_RUNNER_SITE_SWEEP=1` is set. The live page needs a network and Chrome; its form is never
/// submitted and the driver takes the browser offline before the fill.
final class MacSiteSweepUITests: MacUITestCase {
    // Each unlock counts as the authentication for five minutes, since XCUITest can answer no owner prompt.
    override var extraLaunchArguments: [String] { ["-KeeForge.authenticationGracePeriod", "fiveMinutes"] }

    override var databaseFixtures: [DatabaseFixture] {
        Self.databaseNames.map { DatabaseFixture(resourceName: $0, injectedFilename: "\($0).kdbx") }
    }

    private static let databaseNames = ["sites-main", "sites-hard"]
    private static let browserName = "KeeForge Site Sweep"
    private static let liveSite = "instagram"
    /// Sites whose menu shows two accounts, possible matches only, a title-only entry or a login-host entry.
    private static let hardSites = ["amazon", "reddit", "google", "yahoo", "instagram", "bing"]
    /// The look-alike addresses themselves: no real site's entry may show there.
    private static let lookAlikeOrigins = ["https://reddit.com.example.net", "https://notreddit.com",
                                           "https://www.instagram.com.example.net", "https://example.net"]

    private struct SiteList: Decodable {
        struct Site: Decodable { let id: String, loginHost: String }
        let sites: [Site]
    }

    private struct EntryList: Decodable {
        struct Entry: Decodable { let uuid: UUID, db: String, title: String, username: String, password: String }
        struct Expectation: Decodable { let host: String, exact: [String], possible: [String], forbidden: [String] }
        let entries: [Entry]
        let sites: [String: Expectation]
    }

    private var drivers: [E2EDriverProcess] = []
    /// When each `credential` was sent; the app allows 30 per rolling minute.
    private var credentialTimes: [Date] = []

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment["SITE_SWEEP"] == "1" else {
            throw XCTSkip("The site sweep runs only with SITE_SWEEP=1")
        }
        try await super.setUp()
        executionTimeAllowance = 900
    }

    override func configureLaunch(app: XCUIApplication) throws {
        app.launchArguments += ["-KeeForge.blockScreenCapture", "NO"]
    }

    override func tearDown() async throws {
        for (index, driver) in drivers.enumerated() {
            attachText(driver.transcript, named: "driver-\(index)-transcript")
            driver.stop(timeout: 10)
        }
        drivers = []
        try await super.tearDown()
    }

    // MARK: - All origins

    func testAppAnswersForEveryLoginOrigin() throws {
        try failIfSystemAlertIsShown()
        let sites = try decode(SiteList.self, "sites").sites
        let data = try decode(EntryList.self, "entries")
        let client = try startDriver("e2e-client.mjs", ["--host", try embeddedHostURL().path])
        prepareApp()
        XCTAssertEqual(client.call(["cmd": "open"])?["state"] as? String, "unpaired", client.transcript)
        let pairing = client.send(["cmd": "pair", "name": Self.browserName])
        let code = client.waitForEvent("pair-code", id: pairing, timeout: 20)?["code"] as? String
        try allowPairing(code: XCTUnwrap(code, "No pairing code:\n\(client.transcript)"))
        XCTAssertEqual(client.waitForResult(pairing, timeout: 15)?["state"] as? String, "ready", client.transcript)

        var results: [[String: Any]] = [], mismatches: [String] = []
        for site in sites {
            let result = check(site, data: data, client: client)
            results.append(result)
            mismatches += (result["mismatches"] as? [String] ?? []).map { "\(site.id): \($0)" }
        }
        var lookAlikes: [[String: Any]] = []
        for origin in Self.lookAlikeOrigins {
            let reply = request(client, "matches", ["origin": origin]), rows = rows(of: reply)
            lookAlikes.append(["origin": origin, "menu": menu(rows, client: client), "error": reply["error"] ?? NSNull()])
            if reply["ok"] as? Bool != true { mismatches.append("\(origin): matches failed: \(reply)") }
            for row in rows where !(row["title"] as? String ?? "").contains("look-alike") {
                mismatches.append("\(origin): offers \(row["title"] ?? "?")")
            }
        }
        let matched = results.filter { ($0["mismatches"] as? [String])?.isEmpty == true }.count
        try attachJSON([
            "sites": results.count, "matched": matched, "credentialRequests": credentialTimes.count, "mismatches": mismatches,
            "hardCases": results.filter { Self.hardSites.contains($0["site"] as? String ?? "") }
                .map { ["site": $0["site"] ?? "", "origin": $0["origin"] ?? "", "menu": $0["menu"] ?? []] },
            "lookAlikes": lookAlikes, "results": results,
        ], named: "app-sweep")
        XCTAssertEqual(results.count, 50)
        XCTAssertTrue(mismatches.isEmpty, "\(mismatches.count) mismatches:\n\(mismatches.joined(separator: "\n"))")
    }

    /// Offers last for the 8 latest origins only, so each site's logins are requested right after its matches.
    private func check(_ site: SiteList.Site, data: EntryList, client: E2EDriverProcess) -> [String: Any] {
        let origin = "https://\(site.loginHost)"
        var mismatches: [String] = [], credentials: [[String: Any]] = []
        var result: [String: Any] = ["site": site.id, "origin": origin]
        guard let expected = data.sites[site.id] else {
            result["mismatches"] = ["entries.json has no expectation"]
            return result
        }
        if expected.host != site.loginHost { mismatches.append("sites.json says \(site.loginHost), entries.json \(expected.host)") }
        let reply = request(client, "matches", ["origin": origin]), rows = rows(of: reply)
        if reply["ok"] as? Bool != true { mismatches.append("matches failed: \(reply)") }
        if reply["locked"] as? Int != 0 { mismatches.append("locked databases: \(reply["locked"] ?? "none reported")") }
        func titles(exact: Bool) -> [String] {
            rows.filter { $0["exact"] as? Bool == exact }.compactMap { $0["title"] as? String }.sorted()
        }
        let exact = titles(exact: true), possible = titles(exact: false)
        if exact != expected.exact.sorted() { mismatches.append("exact: got \(exact), expected \(expected.exact)") }
        if possible != expected.possible.sorted() { mismatches.append("possible: got \(possible), expected \(expected.possible)") }
        let forbidden = Set(expected.forbidden).intersection(exact + possible)
        if !forbidden.isEmpty { mismatches.append("forbidden offered: \(forbidden.sorted())") }

        for title in expected.exact + expected.possible {
            guard let entry = data.entries.first(where: { $0.title == title }) else {
                mismatches.append("entries.json has no entry \(title)")
                continue
            }
            guard let row = rows.first(where: { $0["title"] as? String == title }) else { continue }
            if UUID(uuidString: row["entry"] as? String ?? "") != entry.uuid { mismatches.append("\(title): another entry's UUID") }
            if row["dbName"] as? String != entry.db { mismatches.append("\(title): from \(row["dbName"] ?? "?"), expected \(entry.db)") }
            if row["username"] as? String != entry.username { mismatches.append("\(title): the row shows \(row["username"] ?? "?")") }
            waitForCredentialAllowance()
            let login = request(client, "credential", ["entry": row["entry"] ?? "", "db": row["db"] ?? "", "origin": origin])
            let usernameRight = login["username"] as? String == entry.username
            let passwordRight = login["password"] as? String == entry.password
            credentials.append(["title": title, "ok": login["ok"] ?? false, "error": login["error"] ?? NSNull(),
                                "usernameRight": usernameRight, "passwordRight": passwordRight])
            if login["ok"] as? Bool != true { mismatches.append("\(title): credential failed: \(login["error"] ?? "no reply")") }
            else if !usernameRight || !passwordRight { mismatches.append("\(title): user name right \(usernameRight), password right \(passwordRight)") }
        }
        result["menu"] = menu(rows, client: client)
        result["credentials"] = credentials
        result["mismatches"] = mismatches
        return result
    }

    private func waitForCredentialAllowance() {
        while credentialTimes.filter({ $0.timeIntervalSinceNow > -62 }).count >= 30 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        credentialTimes.append(Date())
    }

    // MARK: - One live page

    func testInstagramFillsThroughTheRealExtension() throws {
        try failIfSystemAlertIsShown()
        let host = try embeddedHostURL()
        let client = try startDriver("e2e-client.mjs", ["--host", host.path])
        _ = try result(client, ["cmd": "build-extension"], timeout: 60)
        let output = try browserToolURL("site-sweep/sweep.mjs").deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/app-sweep-\(UUID().uuidString)")
        let sweep = try startDriver("site-sweep/sweep.mjs",
                                    ["--browser", "chrome", "--serve", "--host", host.path, "--out", output.path])
        _ = try result(sweep, ["cmd": "start"], timeout: 30)
        prepareApp()
        let pairing = try result(sweep, ["cmd": "pair"], timeout: 60)
        try allowPairing(code: XCTUnwrap(pairing["code"] as? String, "No pairing code: \(pairing)"))
        _ = try result(sweep, ["cmd": "waitPaired", "timeout": 20], timeout: 40)
        let summary = try result(sweep, ["cmd": "runSite", "site": Self.liveSite], timeout: 270)

        for name in ["loaded", "menu", "filled"] {
            guard let png = try? Data(contentsOf: output.appendingPathComponent("chrome-\(Self.liveSite)-\(name).png")) else { continue }
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "\(Self.liveSite)-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let record = try String(contentsOf: output.appendingPathComponent("results.jsonl"), encoding: .utf8)
        attachText(record, named: "\(Self.liveSite)-record")
        XCTAssertEqual(summary["verdict"] as? String, "pass", "\(summary)")
    }

    // MARK: - App and drivers

    /// Both databases unlocked and the bridge on, with no pairing.
    private func prepareApp() {
        for name in Self.databaseNames { unlockSuccessfully(in: openDatabase(named: name)) }
        switchBridgeOnFromClean()
        snap("bridge-on")
    }

    private func allowPairing(code: String) throws {
        let alertCode = pairingCodeElement()
        XCTAssertTrue(alertCode.waitForExistence(timeout: 15), "No pairing alert appeared")
        XCTAssertEqual(alertCode.value as? String, Self.grouped(code), "The alert shows another code")
        snap("pairing-alert")
        let allow = app.buttons["browser-pairing.allow"].firstMatch
        waitUntilEnabled(allow, timeout: 10)
        allow.click()
    }

    private func startDriver(_ script: String, _ arguments: [String]) throws -> E2EDriverProcess {
        let driver = try E2EDriverProcess(script: try browserToolURL(script), arguments: arguments)
        drivers.append(driver)
        return driver
    }

    private func result(_ driver: E2EDriverProcess, _ command: [String: Any], timeout: TimeInterval) throws -> [String: Any] {
        let reply = driver.waitForResult(driver.send(command), timeout: timeout, any: true)
        guard let reply, reply["done"] as? Bool == true else {
            throw NSError(domain: "MacSiteSweepUITests", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "\(command["cmd"] ?? "?"): \(reply.map { "\($0)" } ?? "no reply within \(Int(timeout)) s")\n\(driver.transcript)"])
        }
        return reply["result"] as? [String: Any] ?? [:]
    }

    /// The app's reply, or an `error` of its own when the client failed, so one bad site never ends the sweep.
    private func request(_ client: E2EDriverProcess, _ type: String, _ fields: [String: Any]) -> [String: Any] {
        if type == "matches" { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        let reply = client.waitForResult(client.send(["cmd": "request", "type": type, "fields": fields]), timeout: 20, any: true)
        return reply?["result"] as? [String: Any] ?? ["ok": false, "error": reply?["error"] ?? "no reply"]
    }

    private func rows(of reply: [String: Any]) -> [[String: Any]] { reply["entries"] as? [[String: Any]] ?? [] }

    /// The rows as the extension's menu arranges them; possible matches come under "Other logins for this site".
    private func menu(_ rows: [[String: Any]], client: E2EDriverProcess) -> [[String: Any]] {
        let groups = client.call(["cmd": "menu", "entries": rows])?["groups"] as? [[String: Any]] ?? []
        return groups.map { group in
            ["section": group["exact"] as? Bool == true ? "exact" : "other logins", "databaseHeading": group["name"] ?? NSNull(),
             "rows": (group["entries"] as? [[String: Any]] ?? []).map { ["title": $0["title"] ?? "", "username": $0["username"] ?? ""] }]
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ resource: String) throws -> T {
        try JSONDecoder().decode(type, from: fixtureData(resourceName: resource, resourceExtension: "json"))
    }

    private func attachJSON(_ object: [String: Any], named name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
