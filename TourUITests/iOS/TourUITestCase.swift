import XCTest

/// Base of the iPhone and iPad tour tests: the UI suites' helpers plus steps that carry on.
class TourUITestCase: EntryEditUITestCase, TourTest {
    nonisolated let tourIssues = TourIssueLog()

    var tourPlatform: String {
        "\(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") \(UIDevice.current.systemVersion)"
    }

    /// The seeded databases. Cloud tests start from an empty list.
    var seeds: [DatabaseFixture] { [DatabaseFixture(resourceName: "test", injectedFilename: "test.kdbx")] }
    override var databaseFixtures: [DatabaseFixture] { seeds }

    static let tourFixture = DatabaseFixture(resourceName: "release-tour", injectedFilename: "release-tour.kdbx")

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    override func configureLaunch(app: XCUIApplication) throws {
        try super.configureLaunch(app: app)
        app.launchArguments += ["-KeeForge.autoUnlockWithFaceID", "NO"]
    }

    nonisolated override func record(_ issue: XCTIssue) {
        tourIssues.append(issue)
        super.record(issue)
    }

    func recoverAfterFailedStep() {
        for label in ["OK", "Not Now", "Cancel", "Done", "Close"] {
            let button = app.alerts.buttons[label].firstMatch
            if button.exists { button.tap() }
        }
    }

    // MARK: - App

    /// A launch like a user's, with the databases the seeded launch left.
    func relaunchAsUser(arguments: [String] = []) {
        app.terminate()
        app.launchArguments = Self.defaultSortArguments + ["-KeeForge.autoUnlockWithFaceID", "NO"] + arguments
        app.launchEnvironment = [:]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 30)
    }

    /// What's New covers the first launch without `-ui-testing`.
    func dismissWhatsNew() {
        let done = app.buttons["whats-new.done"]
        if done.waitForExistence(timeout: 4) {
            done.tap()
            _ = done.waitForNonExistence(timeout: 5)
        }
    }

    func alertTexts() -> [String] {
        app.alerts.allElementsBoundByIndex.map { alert in
            ([alert.label] + alert.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: ": ")
        }
    }

    // MARK: - Rows

    func entryTitles() -> [String] { rowTitles("entry.navlink") }
    func groupTitles() -> [String] { rowTitles("group.navlink") }

    /// Rows in screen order. A row's label starts with its title.
    private func rowTitles(_ identifier: String) -> [String] {
        app.descendants(matching: .any).matching(identifier: identifier).allElementsBoundByIndex
            .compactMap { try? $0.snapshot() }
            .sorted { $0.frame.minY < $1.frame.minY }
            .map { String($0.label.prefix { $0 != "," }) }
    }

    func searchHits(_ query: String) -> [String] {
        searchForEntries(matching: query)
        pause(1)
        let hits = labels(of: app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN {'search.entry.navlink', 'entry.navlink'}")))
        dismissSearch()
        return hits
    }

    // MARK: - Settings

    func openSettingsPage(_ link: String) throws {
        if !app.navigationBars["Settings"].exists {
            let gear = app.buttons["database.settings.button"]
            if !gear.exists { revealSidebarIfNeeded() }
            tapElement(try need(gear, "Settings button"))
        }
        let row = any(link)
        if !row.waitForExistence(timeout: 5) || !row.isHittable { _ = revealElement(row) }
        tapElement(try need(row, link))
        pause(0.8)
    }

    func leaveSettingsPage() { tapBackButton() }

    func closeSettings() throws {
        let done = app.navigationBars.buttons["Done"].firstMatch
        if !done.waitForExistence(timeout: 1) { leaveSettingsPage() }
        try need(done, "Settings Done button").tap()
        try check(done.waitForNonExistence(timeout: 5), "Settings stayed open")
    }

    func toggle(_ identifier: String) throws -> XCUIElement {
        let toggle = app.switches[identifier].firstMatch
        _ = toggle.waitForExistence(timeout: 3)
        return try scrolledIntoView(toggle, identifier)
    }

    /// Scrolls until the whole element is well inside the window. XCUITest calls a row that peeks over the
    /// bottom edge hittable, and a tap on it does nothing.
    @discardableResult
    func scrolledIntoView(_ element: XCUIElement, _ what: String) throws -> XCUIElement {
        let window = app.windows.firstMatch.frame
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        var previous = CGRect.null
        for _ in 0..<14 {
            let frame = element.exists ? element.frame : .null
            // The last row of a list stays near the edge.
            if !frame.isNull, frame == previous, window.contains(frame), element.isHittable { return element }
            previous = frame
            if !frame.isNull, frame.minY > window.minY + 110, frame.maxY < window.maxY - 60, element.isHittable { return element }
            let isAbove = !frame.isNull && frame.minY <= window.minY + 110
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: isAbove ? 220 : -220)), withVelocity: .default, thenHoldForDuration: 0.2)
        }
        throw TourFailure("cannot scroll to \(what)")
    }

    /// iOS may offer to save a password typed into a form, some seconds after the form closes.
    func declineSavingPassword() {
        let decline = app.buttons["Not Now"].firstMatch
        guard decline.waitForExistence(timeout: 6) else { return }
        decline.tap()
        _ = decline.waitForNonExistence(timeout: 5)
    }
}
