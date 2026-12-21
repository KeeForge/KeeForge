import XCTest

/// Base of the Mac tour tests: the Mac UI suite's helpers plus steps that carry on.
class MacTourUITestCase: MacUITestCase, TourTest {
    nonisolated let tourIssues = TourIssueLog()

    var tourPlatform: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Mac \(version.majorVersion).\(version.minorVersion)"
    }

    static let tourFixture = DatabaseFixture(resourceName: "release-tour", injectedFilename: "release-tour.kdbx")

    override var extraLaunchArguments: [String] {
        ["-KeeForge.sortOrder", "Title", "-KeeForge.sortAscending", "YES", "-KeeForge.blockScreenCapture", "NO"] + preferences
    }

    /// Preference overrides, as launch arguments.
    var preferences: [String] { [] }

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    nonisolated override func record(_ issue: XCTIssue) {
        tourIssues.append(issue)
        super.record(issue)
    }

    func recoverAfterFailedStep() {
        for _ in 0..<3 { app.typeKey(.escape, modifierFlags: []) }
        if settingsWindow.exists { closeSettings() }
    }

    // MARK: - App

    /// Quits, then launches like a user would, with the databases the last launch left.
    func relaunchAsUser(arguments: [String] = [], keepingWhatsNew: Bool = false) throws {
        if app.state != .notRunning {
            typeCommandShortcut("q")
            try check(app.wait(for: .notRunning, timeout: 20), "⌘Q did not quit KeeForge")
        }
        launchAsUser(arguments: arguments)
        let done = any("whats-new.done")
        if !keepingWhatsNew, done.waitForExistence(timeout: 3) { done.click() }
    }

    private func launchAsUser(arguments: [String]) {
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-KeeForge.autoUnlockWithFaceID", "NO"] + extraLaunchArguments + arguments
        app.launchEnvironment = [:]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 30)
    }

    /// File ▸ Open…, then the panel's Go to Folder.
    func openFile(atPath path: String) throws {
        typeCommandShortcut("o")
        try choose(path: path)
    }

    /// Answers an open or save panel with an absolute path.
    func choose(path: String) throws {
        let panel = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN {'open-panel', 'save-panel'}")).firstMatch
        try need(panel, "the file panel", timeout: 15)
        pause(0.5)
        app.typeKey("g", modifierFlags: [.command, .shift])
        // Typed any earlier, the path goes to the field behind the box.
        let field = try need(app.textFields["PathTextField"].firstMatch, "the panel's Go to Folder box")
        field.typeKey("a", modifierFlags: .command)
        field.typeText(path)
        try check(poll {
            app.typeKey(.return, modifierFlags: [])
            return field.waitForNonExistence(timeout: 2)
        }, "Go to Folder did not accept \(path)")
        pause(0.5)
        app.typeKey(.return, modifierFlags: [])
        pause(1)
    }

    func texts(in element: XCUIElement) -> [String] {
        element.staticTexts.allElementsBoundByIndex.map(displayText(of:)).filter { !$0.isEmpty }
    }

    // MARK: - Database window

    /// Rows in screen order.
    func titles(_ identifier: String, in window: XCUIElement? = nil) -> [String] {
        (window ?? databaseWindow).descendants(matching: .any).matching(identifier: identifier).allElementsBoundByIndex
            .filter { $0.frame.height > 1 }
            .sorted { $0.frame.minY < $1.frame.minY }
            .map(displayText(of:))
    }

    func entry(_ title: String, in window: XCUIElement? = nil) -> XCUIElement {
        (window ?? databaseWindow).descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN {'entry.navlink', 'search.entry.navlink'} AND value == %@", title)).firstMatch
    }

    func showAllEntries() throws {
        try need(any("sidebar.collection.allEntries"), "All Entries in the sidebar").click()
    }

    /// ⌘N, a title, and Save, waiting for the editor to close.
    func addEntry(_ title: String, in window: XCUIElement? = nil, expectSave: Bool = true) throws {
        let window = window ?? databaseWindow
        let field = window.textFields["entry-edit.title-field"].firstMatch
        // ⌘N is dimmed while the last save is still being written.
        try check(poll(20) {
            typeCommandShortcut("n")
            return field.waitForExistence(timeout: 2)
        }, "⌘N opened no editor")
        field.click()
        field.typeText(title)
        let save = window.buttons["entry-edit.save"].firstMatch
        save.click()
        if expectSave { try check(save.waitForNonExistence(timeout: 30), "the editor for '\(title)' stayed open") }
    }

    func lock(_ window: XCUIElement? = nil) throws {
        typeCommandShortcut("l")
        try check(waitForLockedState(in: window ?? databaseWindow, timeout: 30), "⌘L did not lock the database")
    }

    func statusLine(in window: XCUIElement? = nil) -> String {
        displayText(of: (window ?? databaseWindow).descendants(matching: .any).matching(identifier: "sidebar.status-card.line").firstMatch)
    }

    func searchHits(_ query: String) throws -> [String] {
        let field = app.searchFields.firstMatch
        try need(field, "search field")
        waitUntilEnabled(field, timeout: 20)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(query)
        pause(2)
        return titles("search.entry.navlink")
    }

    func clearSearch() {
        let field = app.searchFields.firstMatch
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeKey(.delete, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        pause(0.5)
    }

    /// Clicks every reveal control the detail or sheet shows.
    func reveal(in container: XCUIElement) -> Int {
        let identifiers = Set(container.buttons.allElementsBoundByIndex.map(\.identifier).filter { $0.hasSuffix(".reveal") })
        for identifier in identifiers.sorted() {
            let button = container.buttons[identifier].firstMatch
            if !button.isHittable { scrollIntoView(button, failing: false) }
            if button.isHittable { button.click() }
        }
        return identifiers.count
    }

    // MARK: - Settings

    func openSettings(_ tab: String) throws {
        typeCommandShortcut(",")
        try need(settingsWindow, "Settings")
        selectSettingsTab(named: tab)
        pause(0.8)
    }

    func closeSettings() {
        settingsWindow.buttons["_XCUI:CloseWindow"].firstMatch.click()
        _ = settingsWindow.waitForNonExistence(timeout: 5)
    }

    func setSettingsSwitch(_ identifier: String, on: Bool) throws {
        let query = settingsWindow.descendants(matching: .any).matching(identifier: identifier)
        try need(query.firstMatch, identifier)
        let control = query.allElementsBoundByIndex.first { $0.elementType == .switch || $0.elementType == .checkBox } ?? query.firstMatch
        if control.value as? Int != (on ? 1 : 0) { control.click() }
        try check(poll(5) { control.value as? Int == (on ? 1 : 0) }, "\(identifier) did not turn \(on ? "on" : "off")")
    }
}
