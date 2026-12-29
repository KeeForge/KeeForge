import XCTest

/// Base of the checks `scripts/release-tour/upgrade.sh` runs: one test against the last shipped version, then
/// another against this tree's build installed over it. Everything here must work in both versions.
@MainActor
class UpgradeCheckCase: XCTestCase, TourTest {
    var app: XCUIApplication!
    nonisolated let tourIssues = TourIssueLog()
    var tourPlatform: String { "\(UIDevice.current.name.contains("iPad") ? "iPad" : "iPhone") \(UIDevice.current.systemVersion)" }

    /// The name of the database the check opens.
    var database: String { "" }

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

    // MARK: - Flows both versions understand

    func launch(seeding databases: String? = nil) {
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

    func checkNoAlert(_ moment: String) throws {
        let alerts = app.alerts.allElementsBoundByIndex.map { alert in
            ([alert.label] + alert.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: ": ")
        }
        try check(alerts.isEmpty, "alert \(moment): \(alerts)")
    }

    func openAndUnlock() throws {
        let listed = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'database.row' AND label CONTAINS %@", database)).firstMatch
        let field = app.secureTextFields["unlock.password.field"]
        if !field.waitForExistence(timeout: 2) { try need(listed, "\(database) in the list", timeout: 20).tap() }
        try need(field, "unlock screen", timeout: 20)
        try type(TourFixture.password, into: field)
        try need(app.buttons["unlock.button"], "Unlock").tap()
        try need(app.buttons.matching(identifier: "lock.button").firstMatch, "the unlocked database", timeout: 60)
    }

    func openWork() throws {
        let group = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'group.navlink' AND label CONTAINS 'Work'")).firstMatch
        try need(group, "the Work group").tap()
    }

    func row(_ title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'entry.navlink' AND label BEGINSWITH %@", title)).firstMatch
    }

    func rename(_ title: String, to newTitle: String) throws {
        // A rename leaves its entry open, so the next one starts there.
        let open = app.staticTexts["entry-detail.title"]
        if !(open.exists && open.label == title) {
            if !row(title).waitForExistence(timeout: 2) { try openWork() }
            try need(row(title), "entry \(title)").tap()
        }
        try need(app.buttons["entry-detail.edit"], "Edit").tap()
        try type(newTitle, into: try need(app.textFields["entry-edit.title-field"], "title field"))
        let save = app.buttons["entry-edit.save"]
        save.tap()
        try check(save.waitForNonExistence(timeout: 30), "the editor stayed open after Save")
        try need(app.staticTexts["entry-detail.title"], "the saved entry")
        pause(3)
    }

    func type(_ text: String, into field: XCUIElement) throws {
        field.tap()
        pause(0.8)
        let current = field.value as? String ?? ""
        if !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2))
        }
        field.typeText(text)
    }
}
