import XCTest

/// Real servers on this machine, so these need a simulator.
class TourCloudUITestCase: TourUITestCase {
    override var seeds: [DatabaseFixture] { [] }
    var service: TourServer.Service { .webdav }
    private(set) var server: TourServer.Session!

    func startServer(dav: [String: String]) throws {
        server = try TourServer.Session(service: service, dav: dav)
        let session = server!
        addTeardownBlock { session.close() }
    }

    func fillConnectForm() throws {
        let form = service.formPrefix
        replaceText(in: try need(app.textFields["\(form).server-field"], "server field"), with: server.url)
        replaceText(in: app.textFields["\(form).username-field"], with: server.user)
        let password = revealPasswordTextField(
            in: app.secureTextFields["\(form).password-field"],
            revealingWith: app.buttons["\(form).password-visibility-button"]
        )
        replaceText(in: password, with: server.password)
        dismissKeyboardAfterPasswordFixtureEntry()
        setSwitch(try toggle(service.unencryptedToggle), isOn: true)
        tapElement(try need(app.buttons["\(form).submit"], "Connect"))
    }

    /// Adds `file` from the test's server and waits for its unlock screen.
    func addFromServer(_ file: String) throws {
        let empty = app.buttons["database.empty.add"]
        tapElement(empty.waitForExistence(timeout: 5) ? empty : try need(app.buttons["database.add.button"], "Add Database"))
        tapElement(try need(menuButton(identifier: "database.add.\(service.rawValue)", label: service.name), service.name))
        let connect = app.buttons["cloud.browser.connect.button"].firstMatch
        if connect.waitForExistence(timeout: 5) { connect.tap() }
        try fillConnectForm()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'cloud.browser.file.row' AND label CONTAINS[c] %@", file)).firstMatch
        guard row.waitForExistence(timeout: 30) else {
            let error = app.alerts.firstMatch
            throw TourFailure("\(file) is not in the server's list; error: \(error.exists ? error.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ") : "none")")
        }
        tapElement(row)
        try need(app.secureTextFields["unlock.password.field"], "unlock screen", timeout: 90)
    }

    func waitForServer(_ file: String, toHave titles: [String], timeout: TimeInterval = 40) throws {
        var entries: [String] = []
        let arrived = try poll(timeout) {
            entries = try server.entries(of: file)
            return titles.allSatisfy { title in entries.contains { TourServer.path($0, isEntry: title) } }
        }
        try check(arrived, "KeePassXC reads \(entries) from the server's \(file); expected \(titles)")
    }

    func syncNow() throws {
        tapElement(try need(app.buttons["vault.more"].firstMatch, "More"))
        tapElement(try need(menuButton(identifier: "vault.more.sync", label: "Sync Now"), "Sync Now"))
    }
}

final class TourCloudSavesUITests: TourCloudUITestCase {
    private let file = "tour-cloud.kdbx"

    func testBackgroundSaves() throws {
        try startServer(dav: [file: "test.kdbx"])
        step("bgsave", "connect to WebDAV and unlock") {
            try addFromServer(file)
            unlockSuccessfully()
            return "connected"
        }
        guard currentLockButton().exists else { return }
        step("bgsave", "three quick saves reach the server") {
            openGroup(named: workGroupName)
            let titles = (1...3).map { "Tour Cloud \($0)" }
            for title in titles {
                createEntry(title: title, username: nil, password: nil)
                tapBackButton()
            }
            try waitForServer(file, toHave: titles)
            return "KeePassXC reads all three from the server"
        }
        step("bgsave", "saves while offline and reopens offline") {
            try server.setOnline(false)
            createEntry(title: "Tour Offline", username: nil, password: nil)
            tapBackButton()
            pause(4)
            try check(alertTexts().isEmpty, "alerts after an offline save: \(alertTexts())")
            selectDatabaseView(.groups)
            lockAndReopenVault()
            try need(app.staticTexts["Not synced since opening"], "the 'Not synced since opening' notice", timeout: 40)
            openGroup(named: workGroupName)
            try need(entry(named: "Tour Offline"), "the offline entry after reopening")
            return "the entry is kept and the notice shows"
        }
        step("bgsave", "Sync Now uploads the offline save") {
            try server.setOnline(true)
            selectDatabaseView(.groups)
            try syncNow()
            try waitForServer(file, toHave: ["Tour Offline"])
            try check(poll { !app.staticTexts["Not synced since opening"].exists }, "the notice stayed after Sync Now")
            return "KeePassXC reads it from the server"
        }
        step("bgsave", "everything is there after quitting") {
            relaunchAsUser()
            dismissWhatsNew()
            unlockSuccessfully()
            openGroup(named: workGroupName)
            let expected = ["Tour Cloud 1", "Tour Cloud 2", "Tour Cloud 3", "Tour Offline"]
            try check(poll { expected.allSatisfy(entryTitles().contains) }, "Work lists \(entryTitles())")
            return "\(entryTitles())"
        }
    }
}

final class TourCloudCreateUITests: TourCloudUITestCase {
    func testCreateOnAServer() throws {
        try startServer(dav: ["taken.kdbx": "test.kdbx"])
        step("create", "an existing name is refused") {
            let before = try server.remoteFiles()
            try submitNewDatabase("taken")
            let error = app.staticTexts["database-create.error"]
            try need(error, "an error for a name the folder already has", timeout: 30)
            let message = error.label
            try check(message.contains("already exists"), "the error says '\(message)'")
            try check(try server.remoteFiles() == before, "the server's files changed")
            try cancelNewDatabase()
            return "'\(message)'; the existing file is untouched"
        }
        step("create", "an interrupted create is kept in Cloud Recovery and can be discarded") {
            try submitNewDatabase("unsent") { try self.server.setOnline(false) }
            try need(app.staticTexts["database-create.error"], "an error with the server down", timeout: 60)
            let message = app.staticTexts["database-create.error"].label
            try cancelNewDatabase()
            try server.setOnline(true)

            try openSettingsPage("settings.cloud.link")
            tapElement(try need(any("databases.cloud-recovery"), "Cloud Recovery"))
            let discard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'cloud.recovery.creation.' AND identifier ENDSWITH '.discard'")).firstMatch
            try need(discard, "the interrupted creation in Cloud Recovery")
            if !discard.isHittable { _ = revealElement(discard) }
            discard.tap()
            let confirm = app.alerts.buttons["Discard Changes"].firstMatch
            try need(confirm, "the discard confirmation").tap()
            try check(discard.waitForNonExistence(timeout: 10), "the creation is still listed")
            tapBackButton()
            try closeSettings()
            return "'\(message)'; discarded from Cloud Recovery"
        }
        step("create", "the discarded name can be created again") {
            try submitNewDatabase("unsent")
            try check(poll(60) { currentLockButton().exists }, "the new database did not open: \(createState())")
            try check(try server.remoteFiles()["unsent.kdbx"] != nil, "the server has \(try server.remoteFiles().keys.sorted())")
            _ = try server.entries(of: "unsent.kdbx")
            return "created on the server; KeePassXC opens it"
        }
    }

    private func createState() -> String {
        let error = app.staticTexts["database-create.error"]
        return "error '\(error.exists ? error.label : "none")', alerts \(alertTexts())"
    }

    /// Fills New Database, saves to WebDAV and picks the server's top folder.
    private func submitNewDatabase(_ name: String, beforeCreateHere: () throws -> Void = {}) throws {
        let empty = app.buttons["database.empty.create"]
        if empty.waitForExistence(timeout: 5) {
            tapElement(empty)
        } else {
            tapElement(try need(app.buttons["database.add.button"], "Add Database"))
            tapElement(try need(menuButton(identifier: "database.add.new", label: "New Database"), "New Database"))
        }
        let nameField = try need(app.textFields["database-create.name-field"], "name field")
        // Reveal both passwords before typing: focusing a secure field raises iOS's strong-password sheet.
        let password = revealPasswordTextField(
            in: app.secureTextFields["database-create.password-field"],
            revealingWith: app.buttons["database-create.password-visibility-button"]
        )
        let confirmation = revealPasswordTextField(
            in: app.secureTextFields["database-create.confirm-password-field"],
            revealingWith: app.buttons["database-create.confirm-password-visibility-button"]
        )
        replaceText(in: nameField, with: name)
        dismissKeyboardAfterPasswordFixtureEntry()
        for field in [password, confirmation] {
            replaceVisiblePasswordFixtureText(in: field, with: TourFixture.password)
            dismissKeyboardAfterPasswordFixtureEntry()
        }
        let destination = any("database-create.destination-picker")
        try check(revealElement(destination), "no Save To row")
        tapElement(destination)
        let webDAV = app.buttons.matching(NSPredicate(format: "label CONTAINS 'WebDAV'"))
        try check(poll { webDAV.allElementsBoundByIndex.contains(where: \.isHittable) }, "Save To does not offer WebDAV")
        webDAV.allElementsBoundByIndex.last(where: \.isHittable)?.tap()
        pause(1)
        tapElement(try need(app.buttons["database-create.create-button"], "Create"))

        let createHere = app.buttons["cloud.folder.create-here"].firstMatch
        let connect = app.buttons["cloud.folder.connect.button"].firstMatch
        let serverField = app.textFields["webdav.connect.server-field"]
        _ = poll(20) { createHere.exists || connect.exists || serverField.exists }
        if connect.exists { connect.tap() }
        if !createHere.exists, serverField.waitForExistence(timeout: 5) { try fillConnectForm() }
        try need(createHere, "Create Here in the server's folder", timeout: 30)
        try beforeCreateHere()
        createHere.tap()
    }

    private func cancelNewDatabase() throws {
        for _ in 0..<3 {
            let cancel = app.buttons.matching(NSPredicate(format: "label == 'Cancel'")).allElementsBoundByIndex.last(where: \.isHittable)
            guard let cancel else { break }
            cancel.tap()
            pause(1)
        }
        try check(app.textFields["database-create.name-field"].waitForNonExistence(timeout: 5), "New Database stayed open")
    }

    override func recoverAfterFailedStep() {
        super.recoverAfterFailedStep()
        try? server.setOnline(true)
        app.terminate()
        app.launch()
    }
}

final class TourLargeDatabaseUITests: TourCloudUITestCase {
    private let file = "tour-large.kdbx"

    func testLargeDatabase() throws {
        try startServer(dav: [file: "large"])
        step("speed", "open, save and lock a 25 MB database") {
            let download = try seconds { try addFromServer(file) }
            let unlock = seconds { unlockSuccessfully() }
            openGroup(named: "Group 00")
            tapAddEntry()
            replaceText(in: try need(app.textFields["entry-edit.title-field"], "title field"), with: "Tour Speed Entry")
            let save = app.buttons["entry-edit.save"]
            let saving = try seconds {
                save.tap()
                try check(waitForSaveCompletion(saveButton: save, timeout: 60), "the save did not finish in 60 s")
            }
            selectDatabaseView(.groups)
            let locking = try seconds {
                tapElement(currentLockButton())
                try check(waitForLockedState(timeout: 30), "did not lock in 30 s")
            }
            let reopening = seconds { unlockSuccessfully() }
            try waitForServer(file, toHave: ["Tour Speed Entry"], timeout: 90)
            // Ceilings for a hang, not a benchmark: these times include typing and UI-test overhead.
            try check(unlock < 40 && saving < 15 && locking < 15 && reopening < 40, "too slow")
            return String(format: "connect and download %.0f s, unlock %.0f s, save %.1f s, lock %.1f s, reopen %.0f s, UI-test overhead included; 2,000 entries and three 8 MB attachments",
                          download, unlock, saving, locking, reopening)
        }
    }
}
