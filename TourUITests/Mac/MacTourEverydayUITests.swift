import XCTest

/// What people do with a cloud database every day, the same on every kind of server.
class MacTourEverydayUITestCase: MacTourCloudUITestCase {
    func everydaySteps() throws {
        let name = "everyday-\(UUID().uuidString.prefix(6))"
        let file = "\(name).kdbx"
        try startServer(dav: [file: "test.kdbx"])
        var window: XCUIElement { databaseWindow(named: name) }
        func waitForUpload() throws {
            try check(poll(30) { !statusLine(in: window).contains("waiting") }, "the status card says '\(statusLine(in: window))'")
        }
        func unlockAgain() {
            unlock(password: Self.fixturePassword, in: window)
            waitForVaultToUnlock(in: window, timeout: 60)
        }

        serviceStep(service, "connect, add the database and unlock") {
            unlockSuccessfully(in: try addFromServer(name))
            return statusLine(in: window)
        }
        guard window.exists else { return }
        serviceStep(service, "an edit reaches the server") {
            try addEntry("Everyday Edit", in: window)
            try waitForServer(file, toHave: ["Everyday Edit"])
            return "KeePassXC reads it from the server"
        }
        serviceStep(service, "a change from another device shows after locking and reopening") {
            try waitForUpload()
            try lock(window)
            try server.addEntryElsewhere("Everyday Elsewhere", group: "Work", file: file)
            unlockAgain()
            try check(try searchHits("Everyday Elsewhere") == ["Everyday Elsewhere"], "the window lacks the other device's entry")
            clearSearch()
            return "the entry is there"
        }
        serviceStep(service, "opens and saves offline, and uploads once back online") {
            try lock(window)
            try server.setOnline(false)
            unlockAgain()
            try addEntry("Everyday Offline", in: window)
            pause(3)
            try check(window.sheets.count == 0, "a sheet after an offline save: \(texts(in: window.sheets.firstMatch))")
            try server.setOnline(true)
            try syncNow(window)
            try waitForServer(file, toHave: ["Everyday Edit", "Everyday Elsewhere", "Everyday Offline"])
            return "KeePassXC reads all three from the server"
        }
        serviceStep(service, "everything is there after quitting") {
            try relaunchAsUser()
            unlockSuccessfully(in: openDatabase(named: name))
            let hits = try searchHits("Everyday")
            clearSearch()
            try check(["Everyday Edit", "Everyday Elsewhere", "Everyday Offline"].allSatisfy(hits.contains), "'Everyday' finds \(hits)")
            return "\(hits)"
        }
    }
}

final class MacTourEverydayWebDAVUITests: MacTourEverydayUITestCase {
    override var service: TourServer.Service { .webdav }
    func testEverydaySteps() throws { try everydaySteps() }
}

final class MacTourEverydayNextcloudUITests: MacTourEverydayUITestCase {
    override var service: TourServer.Service { .nextcloud }
    func testEverydaySteps() throws { try everydaySteps() }
}

final class MacTourEverydayFTPUITests: MacTourEverydayUITestCase {
    override var service: TourServer.Service { .ftp }
    func testEverydaySteps() throws { try everydaySteps() }
}
