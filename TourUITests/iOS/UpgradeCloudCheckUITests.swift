import XCTest

/// A cloud database across an update, with two changes still waiting to upload. Its WebDAV server runs on this
/// machine, so it needs a simulator. `upgrade.sh` opens the server's session, which outlives both tests.
final class UpgradeCloudCheckUITests: UpgradeCheckCase {
    override var database: String { "upgrade-cloud" }
    private var file: String { "\(database).kdbx" }
    private let original = "GitHub", uploadedBefore = "GitHub Uploaded Before", waitingFirst = "GitHub Waiting First", waitingBefore = "GitHub Waiting Before", savedAfter = "GitHub After Update"

    private func session() throws -> TourServer.Session {
        let json = try XCTUnwrap(ProcessInfo.processInfo.environment["TOUR_SESSION"], "run this through scripts/release-tour/upgrade.sh")
        return try JSONDecoder().decode(TourServer.Session.self, from: Data(json.utf8))
    }

    func testBeforeUpdate() throws {
        let server = try session()
        // The local check has already reset the list, and its database has to stay there.
        launch()
        step("upgrade-cloud", "the shipped version adds a cloud database and uploads a save") {
            try connect(to: server)
            try openAndUnlock()
            try rename(original, to: uploadedBefore)
            try waitForServer(server, toHave: uploadedBefore)
            try checkNoAlert("after saving")
            return "KeePassXC reads '\(uploadedBefore)' from the server"
        }
        step("upgrade-cloud", "the shipped version keeps two saves made offline") {
            // The upload's receipt is recorded a moment after the file arrives.
            pause(3)
            try server.setOnline(false)
            try rename(uploadedBefore, to: waitingFirst)
            try checkNoAlert("after an offline save")
            try rename(waitingFirst, to: waitingBefore)
            try checkNoAlert("after a second offline save")
            return "'\(waitingFirst)' and then '\(waitingBefore)' are waiting to upload"
        }
    }

    func testAfterUpdate() throws {
        let server = try session()
        step("upgrade-cloud", "the candidate opens it offline with the waiting changes") {
            try server.setOnline(false)
            launch()
            try openAndUnlock()
            try checkNoAlert("after unlocking")
            try openWork()
            try need(row(waitingBefore), "the change that was waiting")
            return "'\(waitingBefore)' is there"
        }
        step("upgrade-cloud", "the candidate uploads the waiting changes without an alert") {
            try server.setOnline(true)
            launch()
            try openAndUnlock()
            try waitForServer(server, toHave: waitingBefore)
            try checkNoAlert("after uploading")
            return "KeePassXC reads '\(waitingBefore)' from the server"
        }
        step("upgrade-cloud", "the candidate saves, and the change survives a relaunch") {
            pause(3)
            try rename(waitingBefore, to: savedAfter)
            try waitForServer(server, toHave: savedAfter)
            launch()
            try openAndUnlock()
            try openWork()
            try need(row(savedAfter), "the change saved after the update")
            try checkNoAlert("after relaunching")
            return "'\(savedAfter)' is on the server and there after a relaunch"
        }
    }

    // MARK: - Flows both versions understand

    private func connect(to server: TourServer.Session) throws {
        let add = app.buttons.matching(NSPredicate(format: "identifier IN {'database.add.button', 'database.empty.add'}")).firstMatch
        try need(add, "Add Database", timeout: 30).tap()
        let webDAV = app.buttons.matching(NSPredicate(format: "identifier == 'database.add.webdav' OR label == 'WebDAV'")).firstMatch
        try need(webDAV, "WebDAV").tap()
        let connect = app.buttons["cloud.browser.connect.button"].firstMatch
        if connect.waitForExistence(timeout: 5) { connect.tap() }
        try type(server.url, into: try need(app.textFields["webdav.connect.server-field"], "server field"))
        try type(server.user, into: app.textFields["webdav.connect.username-field"])
        // Revealed first: focusing a secure field raises iOS's strong-password sheet.
        app.buttons["webdav.connect.password-visibility-button"].tap()
        try type(server.password + "\n", into: try need(app.textFields["webdav.connect.password-field"], "password field"))
        let http = app.switches["webdav.connect.allow-http-toggle"].firstMatch
        try need(http, "Allow HTTP")
        if !http.isHittable { app.swipeUp() }
        let control = http.switches.firstMatch
        if http.value as? String != "1" { (control.exists ? control : http).tap() }
        try check(poll(5) { http.value as? String == "1" }, "Allow HTTP did not turn on")
        let submit = app.buttons["webdav.connect.submit"]
        if submit.exists { submit.tap() }
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'cloud.browser.file.row' AND label CONTAINS[c] %@", file)).firstMatch
        try need(row, "\(file) in the server's list", timeout: 30).tap()
        try need(app.secureTextFields["unlock.password.field"], "unlock screen", timeout: 60)
        let decline = app.buttons["Not Now"].firstMatch
        if decline.waitForExistence(timeout: 6) { decline.tap() }
    }

    private func waitForServer(_ server: TourServer.Session, toHave title: String) throws {
        var entries: [String] = []
        let arrived = try poll(40) {
            entries = try server.entries(of: file)
            return entries.contains { TourServer.path($0, isEntry: title) }
        }
        try check(arrived, "KeePassXC reads \(entries) from the server; expected '\(title)'")
    }
}
