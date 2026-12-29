import XCTest

/// What people do with a cloud database every day, the same on every kind of server.
class TourEverydayUITestCase: TourCloudUITestCase {
    private let file = "everyday.kdbx"

    func everydaySteps() throws {
        try startServer(dav: [file: "test.kdbx"])
        serviceStep(service, "connect, add the database and unlock") {
            try addFromServer(file)
            unlockSuccessfully()
            return "opened from the server's list"
        }
        guard currentLockButton().exists else { return }
        serviceStep(service, "an edit reaches the server") {
            openGroup(named: workGroupName)
            createEntry(title: "Everyday Edit", username: nil, password: nil)
            tapBackButton()
            try waitForServer(file, toHave: ["Everyday Edit"])
            return "KeePassXC reads it from the server"
        }
        serviceStep(service, "a change from another device shows after locking and reopening") {
            selectDatabaseView(.groups)
            try waitForUpload()
            tapElement(currentLockButton())
            try check(waitForLockedState(timeout: 30), "did not lock")
            try server.addEntryElsewhere("Everyday Elsewhere", group: workGroupName, file: file)
            unlockSuccessfully()
            openGroup(named: workGroupName)
            try need(entry(named: "Everyday Elsewhere"), "the other device's entry", timeout: 20)
            try need(entry(named: "Everyday Edit"), "this device's entry")
            return "both entries are there"
        }
        serviceStep(service, "opens and saves offline, and uploads once back online") {
            selectDatabaseView(.groups)
            tapElement(currentLockButton())
            try check(waitForLockedState(timeout: 30), "did not lock")
            try server.setOnline(false)
            unlockSuccessfully()
            openGroup(named: workGroupName)
            createEntry(title: "Everyday Offline", username: nil, password: nil)
            tapBackButton()
            pause(3)
            try check(alertTexts().isEmpty, "alerts after an offline save: \(alertTexts())")
            try server.setOnline(true)
            selectDatabaseView(.groups)
            try syncNow()
            try waitForServer(file, toHave: ["Everyday Edit", "Everyday Elsewhere", "Everyday Offline"])
            return "KeePassXC reads all three from the server"
        }
        serviceStep(service, "everything is there after quitting") {
            relaunchAsUser()
            dismissWhatsNew()
            unlockSuccessfully()
            openGroup(named: workGroupName)
            let expected = ["Everyday Edit", "Everyday Elsewhere", "Everyday Offline"]
            try check(poll { expected.allSatisfy(entryTitles().contains) }, "Work lists \(entryTitles())")
            try check(alertTexts().isEmpty, "alerts: \(alertTexts())")
            return "\(entryTitles())"
        }
    }

    /// The file reaches the server a moment before the app has recorded that it did.
    private func waitForUpload() throws {
        try check(poll(20) { !app.staticTexts["Not synced since opening"].exists }, "still waiting to upload")
        pause(2)
    }

    override func recoverAfterFailedStep() {
        super.recoverAfterFailedStep()
        try? server?.setOnline(true)
    }
}

final class TourEverydayWebDAVUITests: TourEverydayUITestCase {
    override var service: TourServer.Service { .webdav }
    func testEverydaySteps() throws { try everydaySteps() }
}

final class TourEverydayNextcloudUITests: TourEverydayUITestCase {
    override var service: TourServer.Service { .nextcloud }
    func testEverydaySteps() throws { try everydaySteps() }
}

final class TourEverydayFTPUITests: TourEverydayUITestCase {
    override var service: TourServer.Service { .ftp }
    func testEverydaySteps() throws { try everydaySteps() }
}
