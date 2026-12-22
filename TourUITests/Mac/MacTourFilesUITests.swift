import XCTest

final class MacTourRepeatedSavesUITests: MacTourUITestCase {
    func testRepeatedSavesSurviveARelaunch() {
        unlockSuccessfully()
        step("resave", "create, delete, restore and create again") {
            openGroup(named: "Work")
            for title in ["Tour One", "Tour Two", "Tour Three"] { try addEntry(title) }
            try contextMenu("entry-row.delete-context", on: "Tour Two")
            try need(databaseWindow.sheets.buttons["workspace.delete.confirm"].firstMatch, "the delete confirmation").click()
            try check(poll { !entry("Tour Two").exists }, "Tour Two stayed in Work")
            openGroup(named: "Deleted Entries")
            try contextMenu("entry-row.restore-context", on: "Tour Two")
            try check(poll { !entry("Tour Two").exists }, "Tour Two stayed in the Recycle Bin")
            openGroup(named: "Work")
            try need(entry("Tour Two"), "the restored entry")
            try addEntry("Tour Four")
            return "\(titles("entry.navlink"))"
        }
        step("resave", "everything is there after quitting") {
            pause(3)
            try relaunchAsUser()
            let window = openDatabase(named: "test")
            unlockSuccessfully(in: window)
            pause(2)
            try check(window.sheets.count == 0, "a sheet after reopening: \(texts(in: window.sheets.firstMatch))")
            openGroup(named: "Work")
            let expected = ["Tour One", "Tour Two", "Tour Three", "Tour Four"]
            try check(poll { expected.allSatisfy(titles("entry.navlink").contains) }, "Work lists \(titles("entry.navlink"))")
            return "\(titles("entry.navlink")), no alert"
        }
    }

    private func contextMenu(_ identifier: String, on title: String) throws {
        let row = try need(entry(title), title)
        row.rightClick()
        try need(app.menuItems[identifier].firstMatch, "\(identifier) for \(title)").click()
    }
}

final class MacTourUnsavedExportUITests: MacTourUITestCase {
    override func configureLaunch(app: XCUIApplication) throws {
        app.launchEnvironment["UI_TEST_LOCAL_SAVE_CONFLICT_COUNT"] = "1"
    }

    func testExportUnsavedChanges() throws {
        let server = try TourServer.Session()
        addTeardownBlock { server.close() }
        unlockSuccessfully()
        let window = databaseWindow
        step("snapshot", "Database Settings exports unsaved changes") {
            try addEntry("Tour Unsaved Entry", expectSave: false)
            try need(window.sheets.buttons["save-conflict.cancel"].firstMatch, "Save Conflict's Cancel", timeout: 20).click()
            typeCommandShortcut("i")
            let sheet = try need(window.sheets["database-settings.sheet"].firstMatch, "Database Settings")
            let export = sheet.descendants(matching: .any).matching(identifier: "database-details.local-recovery.export-draft").firstMatch
            try need(export, "Export Unsaved Changes").click()
            try choose(path: server.exports)
            var entries: [String] = []
            try check(try poll(20) {
                entries = try server.exportedEntries()
                return !entries.isEmpty
            }, "no exported file")
            try check(entries.contains { TourServer.path($0, isEntry: "Tour Unsaved Entry") }, "KeePassXC reads \(entries)")
            return "KeePassXC opens the copy with the database's password and reads the unsaved entry"
        }
    }
}

final class MacTourKeyFileUITests: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [] }

    func testKeyFileIsRemembered() throws {
        // A name of its own, so an earlier run's row cannot be mistaken for this one.
        let name = "tour-keyfile-\(UUID().uuidString.prefix(6))"
        let server = try TourServer.Session(files: ["\(name).kdbx": "demo-keyfile.kdbx", "\(name).key": "demo-keyfile.key"])
        addTeardownBlock { server.close() }
        var window: XCUIElement { databaseWindow(named: name) }

        step("keyfile", "unlock with a chosen key file") {
            try relaunchAsUser()
            try openFile(atPath: "\(server.files)/\(name).kdbx")
            try need(window, "the database's window", timeout: 20)
            try need(window.buttons["unlock.keyfile.select"].firstMatch, "the key file button").click()
            try choose(path: "\(server.files)/\(name).key")
            try check(poll { showsKeyFile(window, name) }, "the unlock screen shows \(texts(in: window))")
            unlock(password: "demo", in: window)
            waitForVaultToUnlock(in: window)
            return "unlocked"
        }
        step("keyfile", "still chosen after locking") {
            try lock(window)
            try check(poll { showsKeyFile(window, name) }, "the unlock screen shows \(texts(in: window))")
            unlock(password: "demo", in: window)
            waitForVaultToUnlock(in: window)
            return "the password alone unlocks"
        }
        step("keyfile", "still chosen after quitting") {
            try relaunchAsUser()
            openDatabase(named: name)
            try check(poll { showsKeyFile(window, name) }, "the unlock screen shows \(texts(in: window))")
            unlock(password: "demo", in: window)
            waitForVaultToUnlock(in: window)
            return "the password alone unlocks"
        }
    }

    private func showsKeyFile(_ window: XCUIElement, _ name: String) -> Bool {
        texts(in: window).contains { $0.contains("\(name).key") }
    }
}

final class MacTourWhatsNewUITests: MacTourUITestCase {
    func testWhatsNewOnFirstLaunch() {
        step("whatsnew", "shows once after an update") {
            try relaunchAsUser(arguments: ["-KeeForge.whatsNew.presentedVersions", "(\"1.0.0\")"], keepingWhatsNew: true)
            let title = any("whats-new.title")
            try need(title, "What's New on the first launch", timeout: 15)
            let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'whats-new.feature.'")).count
            try check(rows > 0, "What's New lists no feature")
            attachScreen("what's new")
            any("whats-new.done").click()
            try check(title.waitForNonExistence(timeout: 5), "Done did not close What's New")
            // The first launch without the override may show it once and stores that.
            try relaunchAsUser()
            try relaunchAsUser(keepingWhatsNew: true)
            try check(!title.waitForExistence(timeout: 4), "What's New came back on a later launch")
            return "\(rows) features, then not again"
        }
    }
}

final class MacTourLargeDatabaseUITests: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [] }

    func testLargeDatabase() throws {
        let name = "tour-large-\(UUID().uuidString.prefix(6))"
        let server = try TourServer.Session(files: ["\(name).kdbx": "large"])
        addTeardownBlock { server.close() }
        step("speed", "open, save and lock a 25 MB database") {
            try relaunchAsUser()
            try openFile(atPath: "\(server.files)/\(name).kdbx")
            let window = databaseWindow(named: name)
            try need(window, "the database's window", timeout: 20)
            let unlock = seconds { unlockSuccessfully(in: window) }
            let listing = try seconds {
                try showAllEntries()
                try need(window.staticTexts["entry-list.header.title"].firstMatch, "the list header")
                // One query: `titles` reads the whole window again for each of 2,000 rows.
                try need(entry("Entry 19-099", in: window), "the last entry", timeout: 30)
            }
            // From a small list: UI-test queries over 2,000 rows would swamp the save.
            openGroup(named: "Group 00")
            let saving = try seconds { try addEntry("Tour Speed Entry", in: window) }
            let search = try seconds { try check(try searchHits("Entry 07-05").count >= 10, "search misses entries") }
            clearSearch()
            let locking = try seconds { try lock(window) }
            let reopening = seconds { unlockSuccessfully(in: window) }
            let entries = try server.entries(of: "\(name).kdbx", in: "files")
            try check(entries.count == 2001 && entries.contains { $0.hasSuffix("Tour Speed Entry") }, "KeePassXC reads \(entries.count) entries")
            // Ceilings for a hang, not a benchmark: these times include typing and UI-test overhead.
            try check(unlock < 30 && saving < 20 && locking < 15 && reopening < 30, "too slow")
            return String(format: "unlock %.1f s, All Entries %.1f s, save %.1f s, search %.1f s, lock %.1f s, reopen %.1f s, UI-test overhead included; 2,000 entries and three 8 MB attachments",
                          unlock, listing, saving, search, locking, reopening)
        }
    }
}
