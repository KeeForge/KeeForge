import XCTest

/// `scripts/release-tour/upgrade.sh` runs the first test against the last shipped version, then the
/// second against this tree's build installed over it. On a real iPhone or in a simulator.
@MainActor
final class UpgradeCheckUITests: XCTestCase, TourTest {
    var app: XCUIApplication!
    nonisolated let tourIssues = TourIssueLog()
    var tourPlatform: String { "\(UIDevice.current.name.contains("iPad") ? "iPad" : "iPhone") \(UIDevice.current.systemVersion)" }

    private let database = "upgrade-check"
    private let original = "GitHub", savedBefore = "GitHub Before Update", savedAfter = "GitHub After Update"

    override func setUp() async throws {
        continueAfterFailure = true
        executionTimeAllowance = 600
        app = XCUIApplication()
    }

    override func tearDown() async throws {
        app.terminate()
        try await super.tearDown()
    }

    nonisolated override func record(_ issue: XCTIssue) {
        tourIssues.append(issue)
        super.record(issue)
    }

    func recoverAfterFailedStep() {}

    func testBeforeUpdate() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test", withExtension: "kdbx"))
        let payload = [["filename": "\(database).kdbx", "base64": try Data(contentsOf: url).base64EncodedString()]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        launch(seeding: json)
        step("upgrade", "the shipped version saves a local database") {
            try need(app.buttons["database.row"].firstMatch, "the seeded database", timeout: 30)
            launch()
            try openAndUnlock()
            try rename(original, to: savedBefore)
            try checkNoAlert("after saving")
            app.buttons.matching(identifier: "lock.button").firstMatch.tap()
            pause(2)
            return "saved '\(savedBefore)'"
        }
    }

    func testAfterUpdate() {
        step("upgrade", "the candidate opens that database without an alert") {
            launch()
            try openAndUnlock()
            pause(3)
            try checkNoAlert("after unlocking")
            try openWork()
            try need(row(savedBefore), "the change saved before the update")
            attachScreen("unlocked after the update")
            return "'\(savedBefore)' is there"
        }
        step("upgrade", "the candidate saves, and the change survives a relaunch") {
            try rename(savedBefore, to: savedAfter)
            try checkNoAlert("after saving")
            launch()
            try openAndUnlock()
            try openWork()
            try need(row(savedAfter), "the change saved after the update")
            try checkNoAlert("after relaunching")
            return "'\(savedAfter)' is there after a relaunch"
        }
    }

    // MARK: - Flows both versions understand

    private func launch(seeding databases: String? = nil) {
        app.terminate()
        // The screen-protection shield takes taps while Xcode records a device's screen.
        app.launchArguments = ["-KeeForge.autoUnlockWithFaceID", "NO", "-KeeForge.blockScreenCapture", "NO"]
        app.launchEnvironment = [:]
        if let databases {
            app.launchArguments.append("-ui-testing")
            app.launchEnvironment["UI_TEST_DATABASES_JSON"] = databases
        }
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 30)
        let whatsNew = app.buttons["whats-new.done"]
        if databases == nil, whatsNew.waitForExistence(timeout: 6) {
            for _ in 0..<4 where whatsNew.exists {
                whatsNew.tap()
                pause(1.5)
            }
        }
    }

    private func checkNoAlert(_ moment: String) throws {
        let alerts = app.alerts.allElementsBoundByIndex.map { alert in
            ([alert.label] + alert.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: ": ")
        }
        try check(alerts.isEmpty, "alert \(moment): \(alerts)")
    }

    private func openAndUnlock() throws {
        let listed = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'database.row' AND label CONTAINS %@", database)).firstMatch
        let field = app.secureTextFields["unlock.password.field"]
        if !field.waitForExistence(timeout: 2) { try need(listed, "\(database) in the list", timeout: 20).tap() }
        try need(field, "unlock screen", timeout: 20)
        try type(TourFixture.password, into: field)
        try need(app.buttons["unlock.button"], "Unlock").tap()
        try need(app.buttons.matching(identifier: "lock.button").firstMatch, "the unlocked database", timeout: 60)
    }

    private func openWork() throws {
        let group = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'group.navlink' AND label CONTAINS 'Work'")).firstMatch
        try need(group, "the Work group").tap()
    }

    private func row(_ title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'entry.navlink' AND label BEGINSWITH %@", title)).firstMatch
    }

    private func rename(_ title: String, to newTitle: String) throws {
        if !row(title).waitForExistence(timeout: 2) { try openWork() }
        try need(row(title), "entry \(title)").tap()
        try need(app.buttons["entry-detail.edit"], "Edit").tap()
        try type(newTitle, into: try need(app.textFields["entry-edit.title-field"], "title field"))
        let save = app.buttons["entry-edit.save"]
        save.tap()
        try check(save.waitForNonExistence(timeout: 30), "the editor stayed open after Save")
        try need(app.staticTexts["entry-detail.title"], "the saved entry")
        pause(3)
    }

    private func type(_ text: String, into field: XCUIElement) throws {
        field.tap()
        pause(0.8)
        let current = field.value as? String ?? ""
        if !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2))
        }
        field.typeText(text)
    }
}
