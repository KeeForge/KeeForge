import XCTest

/// Real servers on this machine.
class MacTourCloudUITestCase: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [] }
    var service: TourServer.Service { .webdav }
    private(set) var server: TourServer.Session!

    func startServer(dav: [String: String]) throws {
        server = try TourServer.Session(service: service, dav: dav)
        let session = server!
        addTeardownBlock { session.close() }
    }

    func chooseServerType(_ name: String) throws {
        let types = try need(any("connect-server.type"), "the server types")
        try need(types.radioButtons[name].firstMatch, "\(name) in the server types").click()
    }

    func replace(_ field: XCUIElement, with text: String) {
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeKey(.delete, modifierFlags: [])
        field.typeText(text)
    }

    func fillConnectForm() throws {
        let form = service.formPrefix
        replace(try need(app.textFields["\(form).server-field"].firstMatch, "server field"), with: server.url)
        replace(app.textFields["\(form).username-field"].firstMatch, with: server.user)
        replace(app.secureTextFields["\(form).password-field"].firstMatch, with: server.password)
        let unencrypted = any(service.unencryptedToggle)
        if unencrypted.value as? Int != 1 { unencrypted.click() }
        app.buttons["\(form).submit"].firstMatch.click()
    }

    func addFromServer(_ name: String) throws -> XCUIElement {
        try need(databasesWindow.buttons["databases.connect-server"].firstMatch, "Connect to Server").click()
        try chooseServerType(service.name)
        try fillConnectForm()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'cloud.browser.file.row' AND (label CONTAINS %@ OR value CONTAINS %@)", name, name)).firstMatch
        guard row.waitForExistence(timeout: 30) else {
            throw TourFailure("\(name) is not in the server's list; error: \(app.sheets.staticTexts.allElementsBoundByIndex.map { displayText(of: $0) }.joined(separator: " "))")
        }
        row.click()
        try need(app.buttons["remote-browser.open"].firstMatch, "Open").click()
        let window = databaseWindow(named: name)
        if !window.waitForExistence(timeout: 15) { openDatabase(named: name) }
        try need(window.secureTextFields["unlock.password.field"].firstMatch, "the unlock screen", timeout: 30)
        return window
    }

    func waitForServer(_ file: String, toHave titles: [String], timeout: TimeInterval = 40) throws {
        var entries: [String] = []
        let arrived = try poll(timeout) {
            entries = try server.entries(of: file)
            return titles.allSatisfy { title in entries.contains { TourServer.path($0, isEntry: title) } }
        }
        try check(arrived, "KeePassXC reads \(entries) from the server's \(file); expected \(titles)")
    }

    func syncNow(_ window: XCUIElement) throws {
        let button = try need(window.buttons["database.cloud-sync-now"].firstMatch, "Sync Now")
        waitUntilEnabled(button, timeout: 20)
        button.click()
    }

    override func recoverAfterFailedStep() {
        super.recoverAfterFailedStep()
        try? server?.setOnline(true)
    }
}

final class MacTourCloudSavesUITests: MacTourCloudUITestCase {
    func testBackgroundSavesAndMerge() throws {
        let name = "tour-cloud-\(UUID().uuidString.prefix(6))"
        let file = "\(name).kdbx"
        try startServer(dav: [file: "test.kdbx"])
        var window: XCUIElement { databaseWindow(named: name) }

        step("bgsave", "connect to WebDAV and unlock") {
            unlockSuccessfully(in: try addFromServer(name))
            return statusLine(in: window)
        }
        guard window.exists else { return }
        step("bgsave", "four quick saves reach the server") {
            let titles = (1...4).map { "Tour Cloud \($0)" }
            for title in titles { try addEntry(title, in: window) }
            try waitForServer(file, toHave: titles)
            return "KeePassXC reads all four from the server"
        }
        step("bgsave", "saves while offline and reopens offline") {
            try server.setOnline(false)
            try addEntry("Tour Offline 1", in: window)
            try check(poll(30) { statusLine(in: window).contains("waiting to upload") }, "the status card says '\(statusLine(in: window))'")
            try check(window.sheets.count == 0, "a sheet after an offline save: \(texts(in: window.sheets.firstMatch))")
            try lock(window)
            unlock(password: Self.fixturePassword, in: window)
            waitForVaultToUnlock(in: window, timeout: 60)
            try addEntry("Tour Offline 2", in: window)
            try check(poll(30) { statusLine(in: window).contains("2 changes waiting") }, "the status card says '\(statusLine(in: window))'")
            return statusLine(in: window)
        }
        step("bgsave", "Sync Now uploads the offline saves") {
            try server.setOnline(true)
            try syncNow(window)
            try waitForServer(file, toHave: ["Tour Offline 1", "Tour Offline 2"])
            return "KeePassXC reads both from the server"
        }
        step("merge", "a change made elsewhere is merged") {
            try check(poll(20) { !statusLine(in: window).contains("waiting") }, "still uploading: \(statusLine(in: window))")
            try server.addEntryElsewhere("Tour Elsewhere", group: "Work", file: file)
            try addEntry("Tour Here", in: window)
            let merge = window.sheets.buttons.matching(NSPredicate(format: "identifier IN {'pending-upload-push.merge', 'save-conflict.merge'}")).firstMatch
            pause(5)
            if !merge.exists { try? syncNow(window) }
            let asked = merge.waitForExistence(timeout: 20)
            if asked { merge.click() }
            let summary = window.sheets.buttons["merge-summary.ok"].firstMatch
            if summary.waitForExistence(timeout: 15) { summary.click() }
            try waitForServer(file, toHave: ["Tour Elsewhere", "Tour Here"])
            try showAllEntries()
            try check(try searchHits("Tour Elsewhere") == ["Tour Elsewhere"], "the window lacks the other program's entry")
            clearSearch()
            return "\(asked ? "after Merge Changes" : "without asking"), the server and the window have both entries"
        }
        step("bgsave", "everything is there after quitting") {
            try relaunchAsUser()
            unlockSuccessfully(in: openDatabase(named: name))
            let expected = ["Tour Cloud 1", "Tour Cloud 4", "Tour Offline 1", "Tour Offline 2", "Tour Here"]
            let hits = try searchHits("Tour")
            clearSearch()
            try check(expected.allSatisfy(hits.contains), "'Tour' finds \(hits)")
            return "\(hits.count) tour entries"
        }
    }
}

final class MacTourCloudCreateUITests: MacTourCloudUITestCase {
    func testCreateOnAServer() throws {
        try startServer(dav: ["taken.kdbx": "test.kdbx"])
        step("nextcloud", "Connect to Server offers Nextcloud by name") {
            try need(databasesWindow.buttons["databases.connect-server"].firstMatch, "Connect to Server").click()
            try chooseServerType("Nextcloud")
            let caption = "Enter the address you use to open Nextcloud in a browser"
            let shown = app.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@ OR label BEGINSWITH %@", caption, caption)).firstMatch
            let found = shown.waitForExistence(timeout: 5)
            app.typeKey(.escape, modifierFlags: [])
            try check(found, "the Nextcloud form does not explain the address")
            return "its own form, asking for the browser address"
        }
        step("create", "an existing name is refused") {
            let before = try server.remoteFiles()
            try submitNewDatabase("taken")
            let message = try dismissFailure()
            try check(message.contains("already exists"), "the alert says '\(message)'")
            try check(try server.remoteFiles() == before, "the server's files changed")
            try cancelNewDatabase()
            return "'\(message)'; the existing file is untouched"
        }
        let name = "tour-unsent-\(UUID().uuidString.prefix(6))"
        step("create", "an interrupted create is kept in Cloud Recovery and can be discarded") {
            try submitNewDatabase(name) { try server.setOnline(false) }
            let message = try dismissFailure()
            try cancelNewDatabase()
            try server.setOnline(true)
            chooseMenuItem("Cloud Recovery", inMenu: "File")
            let sheet = try need(any("cloud-recovery.sheet"), "Cloud Recovery")
            let discards = sheet.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'cloud.recovery.creation.' AND identifier ENDSWITH '.discard'"))
            try need(discards.firstMatch, "the interrupted creation")
            // Also clears creations an earlier, interrupted tour left.
            for _ in 0..<discards.count {
                let count = discards.count
                discards.firstMatch.click()
                let confirm = app.buttons.matching(NSPredicate(format: "(title == 'Discard Changes' OR label == 'Discard Changes') AND NOT identifier ENDSWITH '.discard'"))
                try check(poll { confirm.allElementsBoundByIndex.contains(where: \.isHittable) }, "no discard confirmation")
                confirm.allElementsBoundByIndex.last(where: \.isHittable)?.click()
                try check(poll { discards.count < count }, "the creation is still listed")
            }
            try need(sheet.buttons["Done"].firstMatch, "Done").click()
            return "'\(message)'; discarded from Cloud Recovery"
        }
        step("create", "the discarded name can be created again") {
            try submitNewDatabase(name)
            let window = databaseWindow(named: name)
            try need(window, "the new database's window", timeout: 60)
            try check(try server.remoteFiles()["\(name).kdbx"] != nil, "the server has \(try server.remoteFiles().keys.sorted())")
            _ = try server.entries(of: "\(name).kdbx")
            return "created on the server; KeePassXC opens it"
        }
    }

    /// Fills New Database, saves to WebDAV and picks the server's top folder.
    private func submitNewDatabase(_ name: String, beforeCreateHere: () throws -> Void = {}) throws {
        showDatabasesWindow()
        chooseMenuItem("New Database…", inMenu: "File")
        replace(try need(app.textFields["database-create.name-field"].firstMatch, "name field"), with: name)
        for field in ["password-field", "confirm-password-field"] {
            replace(try need(app.secureTextFields["database-create.\(field)"].firstMatch, field), with: Self.fixturePassword)
        }
        try need(any("database-create.destination-picker"), "Save To").click()
        let destination = app.menuItems.matching(NSPredicate(format: "title CONTAINS 'WebDAV' OR title CONTAINS '127.0.0.1'"))
        try check(poll { destination.allElementsBoundByIndex.contains(where: \.isHittable) }, "Save To does not offer WebDAV")
        destination.allElementsBoundByIndex.last(where: \.isHittable)?.click()
        pause(1)
        try need(any("database-create.create-button"), "Create").click()
        let createHere = app.buttons["cloud.folder.create-here"].firstMatch
        let serverField = app.textFields["webdav.connect.server-field"].firstMatch
        _ = poll(20) { createHere.exists || serverField.exists }
        if serverField.exists { try fillConnectForm() }
        try need(createHere, "Create Here", timeout: 30)
        waitUntilEnabled(createHere, timeout: 20)
        try beforeCreateHere()
        createHere.click()
    }

    /// The "Couldn’t Create Database" alert's message, after OK.
    private func dismissFailure() throws -> String {
        let title = "Couldn’t Create Database"
        let alert = app.sheets.containing(NSPredicate(format: "value == %@ OR label == %@", title, title))
        try check(poll(60) { alert.allElementsBoundByIndex.contains { $0.buttons["OK"].exists } }, "no '\(title)' alert")
        let shown = alert.allElementsBoundByIndex.last { $0.buttons["OK"].exists }
        let message = shown.map { texts(in: $0).last ?? "" } ?? ""
        shown?.buttons["OK"].firstMatch.click()
        return message
    }

    private func cancelNewDatabase() throws {
        let nameField = app.textFields["database-create.name-field"].firstMatch
        for _ in 0..<4 where app.sheets.count > 0 {
            app.sheets.buttons.matching(NSPredicate(format: "title == 'Cancel'")).allElementsBoundByIndex.last(where: \.isHittable)?.click()
            pause(1)
        }
        try check(nameField.waitForNonExistence(timeout: 5), "New Database stayed open")
    }
}
