import XCTest

@MainActor
class KeeForgeUITestCase: XCTestCase {
    private static let uiTestDatabasesJSONEnv = "UI_TEST_DATABASES_JSON"
    private static let uiTestKeyFileBase64Env = "UI_TEST_KEYFILE_BASE64"
    private static let uiTestKeyFileFilenameEnv = "UI_TEST_KEYFILE_FILENAME"
    private static let passwordDeleteCount = 128

    /// Generous element-appearance timeout tuned for Xcode Cloud's slower,
    /// 4-way-parallel simulators, where sheets and detail screens can take
    /// noticeably longer to settle than on a local machine. Local runs settle
    /// well under this, so raising it costs nothing on the happy path.
    static let ciElementTimeout: TimeInterval = 15

    /// Mirrors `DatabaseListStore`'s UI-test payload dispositions. Absent =
    /// the historical behavior: the fixture is written to a per-launch tmp
    /// directory and registered.
    enum DatabaseFixtureDisposition: String {
        /// Written to Documents but NOT registered — the app's launch
        /// `DocumentsVaultScanner` scan must discover it.
        case documentsUnregistered = "documents-unregistered"
        /// Registered as Documents-resident, then the file is deleted so the
        /// reference points at a missing resident file.
        case documentsMissing = "documents-missing"
    }

    struct DatabaseFixture {
        let resourceName: String
        let resourceExtension: String
        let injectedFilename: String
        let disposition: DatabaseFixtureDisposition?

        init(
            resourceName: String,
            resourceExtension: String = "kdbx",
            injectedFilename: String,
            disposition: DatabaseFixtureDisposition? = nil
        ) {
            self.resourceName = resourceName
            self.resourceExtension = resourceExtension
            self.injectedFilename = injectedFilename
            self.disposition = disposition
        }
    }

    enum SwipeDirection {
        case up
        case down
    }

    static let defaultSortArguments = [
        "-KeeForge.sortOrder", "Title",
        "-KeeForge.sortAscending", "YES",
    ]

    var app: XCUIApplication!

    /// Override in subclasses to use a different database fixture (e.g. "demo-keyfile").
    var databaseFixtureName: String { "test" }
    var databaseFixtures: [DatabaseFixture] {
        [DatabaseFixture(resourceName: databaseFixtureName, injectedFilename: "\(databaseFixtureName).kdbx")]
    }

    /// Override in subclasses to inject a key file fixture (e.g. "demo-keyfile", extension "key").
    var keyFileFixtureName: String? { nil }
    var keyFileFixtureExtension: String { "key" }

    override func setUp() async throws {
        continueAfterFailure = false
        executionTimeAllowance = 300

        app = XCUIApplication()

        let payloads = try databaseFixtures.map { fixture -> [String: String] in
            guard let fixtureURL = Bundle(for: KeeForgeUITestCase.self).url(
                forResource: fixture.resourceName,
                withExtension: fixture.resourceExtension
            ) else {
                throw NSError(
                    domain: "KeeForgeUITests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Missing \(fixture.resourceName).\(fixture.resourceExtension) fixture in test bundle"]
                )
            }

            let fixtureData = try Data(contentsOf: fixtureURL)
            var payload = [
                "filename": fixture.injectedFilename,
                "base64": fixtureData.base64EncodedString(),
            ]
            if let disposition = fixture.disposition {
                payload["disposition"] = disposition.rawValue
            }
            return payload
        }

        // The app saves the last sort choice, so without this one class's sort leaks into the next.
        app.launchArguments += Self.defaultSortArguments + ["-ui-testing"]
        let payloadData = try JSONSerialization.data(withJSONObject: payloads, options: [])
        app.launchEnvironment[Self.uiTestDatabasesJSONEnv] = String(decoding: payloadData, as: UTF8.self)

        if let keyFileName = keyFileFixtureName {
            let ext = keyFileFixtureExtension
            guard let keyFileURL = Bundle(for: KeeForgeUITestCase.self).url(forResource: keyFileName, withExtension: ext) else {
                throw NSError(domain: "KeeForgeUITests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing \(keyFileName).\(ext) fixture in test bundle"])
            }
            let keyFileData = try Data(contentsOf: keyFileURL)
            app.launchEnvironment[Self.uiTestKeyFileBase64Env] = keyFileData.base64EncodedString()
            app.launchEnvironment[Self.uiTestKeyFileFilenameEnv] = "\(keyFileName).\(ext)"
        }

        try configureLaunch(app: app)
        app.launch()
        app.activate()
        _ = app.wait(for: .runningForeground, timeout: 30)
        let databaseRow = app.buttons["database.row"].firstMatch
        let passwordField = app.secureTextFields["unlock.password.field"]
        let lockButton = app.buttons["lock.button"]
        let deadline = Date().addingTimeInterval(30)

        while Date() < deadline {
            if databaseRow.exists || passwordField.exists || lockButton.exists {
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    func configureLaunch(app: XCUIApplication) throws {}

    func fixtureData(resourceName: String, resourceExtension: String) throws -> Data {
        guard let fixtureURL = Bundle(for: KeeForgeUITestCase.self).url(
            forResource: resourceName,
            withExtension: resourceExtension
        ) else {
            throw NSError(
                domain: "KeeForgeUITests",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Missing \(resourceName).\(resourceExtension) fixture in test bundle"]
            )
        }

        return try Data(contentsOf: fixtureURL)
    }

    func unlock(password: String) {
        openFirstDatabaseFromListIfNeeded()

        let passwordField = app.secureTextFields["unlock.password.field"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 10), "Password field did not appear")

        replaceText(in: passwordField, with: password)
        app.buttons["unlock.button"].tap()
    }

    func unlockSuccessfully(file: StaticString = #filePath, line: UInt = #line) {
        // Unlocking is flaky under Cloud's 4-way-parallel simulators: the
        // password can be typed before the field/keyboard is fully ready, which
        // surfaces as a "wrong password" error even though the fixture password
        // is correct. Retry the whole unlock a couple of times when the vault
        // reports an unlock error, and only fall through to the asserting waiter
        // (which surfaces the real error message) on the final attempt.
        let maxAttempts = 3
        for _ in 1 ..< maxAttempts {
            unlock(password: "testpassword123")
            if pollUnlockOutcome(timeout: 30) == .unlocked {
                return
            }
            // Let the unlock screen settle (error shown, field re-enabled)
            // before re-entering the password.
            _ = app.secureTextFields["unlock.password.field"].waitForExistence(timeout: 5)
        }

        unlock(password: "testpassword123")
        waitForVaultToUnlock(file: file, line: line)
    }

    private enum UnlockOutcome {
        case unlocked
        case failed
    }

    /// Polls until the vault unlocks (a `lock.button` appears), a non-empty
    /// unlock error surfaces, or `timeout` elapses. Non-asserting so callers
    /// can retry; `waitForVaultToUnlock` remains the asserting variant.
    private func pollUnlockOutcome(timeout: TimeInterval) -> UnlockOutcome {
        let lockButtonQuery = app.buttons.matching(identifier: "lock.button")
        let errorLabel = app.staticTexts["unlock.error.label"]
        let deadline = Date().addingTimeInterval(timeout)

        repeat {
            if lockButtonQuery.allElementsBoundByIndex.contains(where: \.exists) {
                return .unlocked
            }
            // A portrait iPad on iPadOS 18 opens the database with its sidebar, and so the Lock button, hidden.
            if app.secureTextFields["unlock.password.field"].exists == false { revealSidebarIfNeeded(timeout: 1) }
            if errorLabel.exists,
               errorLabel.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                return .failed
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline

        return .failed
    }

    func replaceText(in element: XCUIElement, with text: String) {
        // Make sure the field is actually present and focusable before typing;
        // tapping (or coordinate-tapping) a not-yet-ready field is a common
        // source of dropped keystrokes on slower CI simulators.
        _ = element.waitForExistence(timeout: 10)
        var lastEntryDiagnostic = "keyboard focus could not be established"

        for attempt in 1...3 {
            guard focusFieldForTyping(element) else {
                if attempt < 3 {
                    dismissKeyboardForFocusRetry()
                }
                continue
            }

            // Clearing an empty field is needless work, and on iPad it has left the app
            // animating until the test ran out of time.
            if isEmptyTextField(element) == false {
                if element.elementType == .textField {
                    // A centre tap can leave the caret mid-text on a narrow field, where
                    // backspaces miss everything after it. Tap the trailing edge: on a
                    // trailing-aligned field the text ends there.
                    element.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                        .withOffset(CGVector(dx: -1, dy: 0))
                        .tap()
                    // A tap can leave the caret in front of trailing-aligned text,
                    // where backspaces delete nothing; selecting all does not
                    // depend on where the caret landed.
                    element.typeKey("a", modifierFlags: .command)
                }
                element.typeText(deleteSequence(for: element))
            }
            element.typeText(text)

            if enteredTextMatches(element, expected: text) {
                return
            }

            lastEntryDiagnostic = entryDiagnostic(for: element, expected: text)
            if attempt < 3 {
                dismissKeyboardForFocusRetry()
            }
        }

        XCTFail(
            "Could not enter text into '\(element.identifier)' after 3 attempts: \(lastEntryDiagnostic)"
        )
    }

    func revealPasswordTextField(
        in secureField: XCUIElement,
        revealingWith visibilityButton: XCUIElement
    ) -> XCUIElement {
        let fieldIdentifier = secureField.identifier
        XCTAssertTrue(secureField.waitForExistence(timeout: 5), "Password field was not visible")
        XCTAssertTrue(visibilityButton.waitForExistence(timeout: 5), "Password visibility control was not visible")

        let showLabel = visibilityButton.label
        XCTAssertTrue(showLabel.hasPrefix("Show "), "Password visibility control was not showing a masked field")
        tapElement(visibilityButton)

        let revealedField = app.textFields[fieldIdentifier]
        XCTAssertTrue(revealedField.waitForExistence(timeout: 5), "Revealed password field was not visible")
        XCTAssertEqual(
            visibilityButton.label,
            "Hide \(showLabel.dropFirst("Show ".count))",
            "Password visibility control did not report revealed text"
        )
        return revealedField
    }

    /// Enters a public creation or master-key fixture after its password row
    /// has been revealed. Keep this separate from `replaceText`: these forms
    /// use Return only to dismiss the keyboard between fixture fields, and
    /// direct `tap()` lets XCTest scroll the next field above that keyboard.
    func replaceVisiblePasswordFixtureText(in element: XCUIElement, with text: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "Visible password fixture field was not present")
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Visible password fixture field before entry"
        screenshot.lifetime = .deleteOnSuccess
        add(screenshot)
        element.tap()

        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 2),
            "Visible password fixture field did not raise the keyboard"
        )
        XCTAssertNotEqual(
            elementReportsKeyboardFocus(element),
            false,
            "Visible password fixture field did not receive keyboard focus"
        )

        element.typeText(deleteSequence(for: element))
        element.typeText(text)
        XCTAssertTrue(
            enteredTextMatches(element, expected: text),
            "Visible password fixture field did not retain the expected text"
        )
    }

    /// Creation and master-key fixture fields have no submit action. On the
    /// SE3 simulator, Return reliably dismisses their keyboard before moving
    /// to the next visible password field; do not use this for general text.
    func dismissKeyboardAfterPasswordFixtureEntry() {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 2), "Password fixture keyboard was not visible")
        app.typeText(XCUIKeyboardKey.return.rawValue)
        XCTAssertTrue(
            keyboard.waitForNonExistence(timeout: 2),
            "Return did not dismiss the password fixture keyboard"
        )
    }

    /// An empty text field reports its placeholder as its value. Secure fields never count: their value can lag.
    private func isEmptyTextField(_ element: XCUIElement) -> Bool {
        guard element.elementType == .textField, let value = element.value as? String else { return false }
        return value.isEmpty || value == element.placeholderValue
    }

    private func deleteSequence(for element: XCUIElement) -> String {
        let currentLength = (element.value as? String)?.count ?? 0
        return String(
            repeating: XCUIKeyboardKey.delete.rawValue,
            count: max(Self.passwordDeleteCount, currentLength)
        )
    }

    private func enteredTextMatches(_ element: XCUIElement, expected: String) -> Bool {
        // Secure-field accessibility values can lag behind typing on CI.
        let deadline = Date().addingTimeInterval(Self.ciElementTimeout)

        repeat {
            if let value = element.value as? String {
                if element.elementType == .secureTextField {
                    if value == expected || (isMaskedSecureValue(value) && value.count == expected.count) {
                        return true
                    }
                } else if value == expected {
                    return true
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline

        return false
    }

    private func isMaskedSecureValue(_ value: String) -> Bool {
        value.allSatisfy { $0 == "•" }
    }

    private func entryDiagnostic(for element: XCUIElement, expected: String) -> String {
        guard let value = element.value as? String else {
            return "the field did not expose a value"
        }

        if element.elementType == .secureTextField {
            if isMaskedSecureValue(value) {
                return "the masked value had \(value.count) characters; expected \(expected.count)"
            }
            return "the secure field exposed an unexpected non-masked value"
        }

        let matched = zip(value, expected).prefix { $0 == $1 }.count
        return "the plaintext value had \(value.count) characters, expected \(expected.count), first differing at \(matched): '\(value.dropFirst(max(0, matched - 4)).prefix(12))'"
    }

    /// Taps `element` to give it keyboard focus before typing. On compact
    /// devices (e.g. iPhone SE) a form field lower on screen can sit underneath
    /// the software keyboard raised by a previously-focused field; a plain
    /// center tap then lands on the keyboard, focus never moves, and the
    /// following `typeText` fails with "Neither element nor any descendant has
    /// keyboard focus". Scroll the field clear of the keyboard first. On tall
    /// devices nothing is occluded, so the scroll loop is a no-op.
    ///
    /// A tap can also miss the field entirely while the screen is still
    /// animating in, which surfaces as the same typing failure. Typing
    /// unfocused is not recoverable — `typeText` fails the test outright — so
    /// re-tap until the keyboard comes up. `XCUIElement.hasFocus` is not a
    /// usable signal here: SwiftUI text fields report `false` even while
    /// focused. The AX keyboard-focus attribute is a fallback when the
    /// keyboard has not yet appeared in the accessibility hierarchy.
    private func focusFieldForTyping(_ element: XCUIElement) -> Bool {
        for _ in 0 ..< 3 {
            scrollFieldClearOfKeyboard(element)
            tapElement(element)
            let keyboardIsVisible = app.keyboards.firstMatch.waitForExistence(timeout: 2)
            let focus = elementReportsKeyboardFocus(element)
            // A raised keyboard alone is not proof the tap moved focus: when a
            // previous field already had the keyboard up, a missed tap (e.g.
            // the field settling right at the keyboard's top edge on a 5.4"
            // device) leaves focus on the old field and `typeText` fails.
            // The AX-level keyboard-focus attribute is reliable where
            // `hasFocus` is not; when it confirms — or can't deny — focus,
            // we're done, otherwise scroll and tap again.
            if keyboardIsVisible, focus != false {
                return true
            }
            if focus == true {
                return true
            }
            // Focus is confirmed stuck on another field. On short forms the
            // scroll above can't create room, so every retap keeps landing on
            // the raised keyboard (seen with the creation form's confirm field
            // on the iPhone 17 Pro simulator). Dismiss the keyboard instead;
            // the next tap then reaches an unoccluded field.
            dismissKeyboardForFocusRetry()
        }

        return false
    }

    /// Downward drag on the scroll container — Form's interactive
    /// scroll-dismissal drops the keyboard — so a stuck-focus retap in
    /// `focusFieldForTyping` gets an unoccluded target.
    private func dismissKeyboardForFocusRetry() {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists, let container = scrollableContainer(), container.exists else { return }
        let start = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let end = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        start.press(forDuration: 0.05, thenDragTo: end)

        let deadline = Date().addingTimeInterval(2)
        while keyboard.exists, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
    }

    /// Three-state focus probe: `true`/`false` from the AX keyboard-focus
    /// attribute, `nil` when the attribute is unavailable on this runtime.
    private func elementReportsKeyboardFocus(_ element: XCUIElement) -> Bool? {
        let deadline = Date().addingTimeInterval(1.5)
        var sawAttribute = false
        repeat {
            guard element.exists,
                  let focused = element.value(forKey: "hasKeyboardFocus") as? Bool else {
                return sawAttribute ? false : nil
            }
            sawAttribute = true
            if focused {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return false
    }

    private func scrollFieldClearOfKeyboard(_ element: XCUIElement) {
        let keyboard = app.keyboards.firstMatch
        // No keyboard up yet → the field can't be occluded by one.
        guard keyboard.exists, element.exists else { return }
        guard let container = scrollableContainer(), container.exists else { return }

        var attempts = 0
        while attempts < 6,
              keyboard.exists,
              element.exists,
              element.frame.maxY > keyboard.frame.minY - 12 {
            // Gentle upward drag (≈20% of the container) so the field rises
            // above the keyboard without overshooting past the top edge.
            let start = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
            let end = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
            start.press(forDuration: 0.05, thenDragTo: end)
            attempts += 1
        }
    }

    func databaseRow(containing text: String) -> XCUIElement {
        let cell = app.cells.matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
        if cell.exists {
            return cell
        }

        return app.buttons.matching(
            NSPredicate(format: "identifier == 'database.row' AND label CONTAINS[c] %@", text)
        ).firstMatch
    }

    func tapElement(_ element: XCUIElement) {
        if element.isHittable {
            element.tap()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    func firstExistingElement(in query: XCUIElementQuery) -> XCUIElement {
        let candidates = query.allElementsBoundByIndex
        return candidates.first(where: { $0.exists && $0.isHittable })
            ?? candidates.first(where: { $0.exists })
            ?? query.firstMatch
    }

    func currentLockButton() -> XCUIElement {
        firstExistingElement(in: app.buttons.matching(identifier: "lock.button"))
    }

    @discardableResult
    func openDatabase(
        named name: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let row = databaseRow(containing: name)
        XCTAssertTrue(row.waitForExistence(timeout: timeout), "Database '\(name)' was not visible", file: file, line: line)
        tapElement(row)

        let passwordField = app.secureTextFields["unlock.password.field"]
        let chooseDifferentButton = app.buttons["unlock.choose-different"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)

        repeat {
            if passwordField.exists || chooseDifferentButton.exists || currentLockButton().exists {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline

        XCTFail(
            "Database '\(name)' did not open into an unlock or vault screen within \(timeout) seconds",
            file: file,
            line: line
        )
        return false
    }

    @discardableResult
    func waitForVaultToUnlock(
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let lockButtonQuery = app.buttons.matching(identifier: "lock.button")
        let errorLabel = app.staticTexts["unlock.error.label"]
        let deadline = Date().addingTimeInterval(timeout)
        var lastErrorMessage: String?

        repeat {
            if lockButtonQuery.allElementsBoundByIndex.contains(where: \.exists) {
                return true
            }
            // A portrait iPad on iPadOS 18 opens the database with its sidebar, and so the Lock button, hidden.
            if app.secureTextFields["unlock.password.field"].exists == false { revealSidebarIfNeeded(timeout: 1) }

            if errorLabel.exists {
                let message = errorLabel.label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !message.isEmpty {
                    lastErrorMessage = message
                }
            }

            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline

        if let lastErrorMessage {
            XCTFail("Vault did not unlock. Last error: \(lastErrorMessage)", file: file, line: line)
        } else {
            XCTFail("Vault did not unlock within \(timeout) seconds", file: file, line: line)
        }
        return false
    }

    @discardableResult
    func waitForDatabaseList(timeout: TimeInterval = 10) -> Bool {
        let databaseRow = app.buttons["database.row"].firstMatch
        return databaseRow.waitForExistence(timeout: timeout)
    }

    @discardableResult
    func waitForLockedState(timeout: TimeInterval = 10) -> Bool {
        let databaseRow = app.buttons["database.row"].firstMatch
        let passwordField = app.secureTextFields["unlock.password.field"]
        let chooseDifferentButton = app.buttons["unlock.choose-different"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)

        repeat {
            if databaseRow.exists || passwordField.exists || chooseDifferentButton.exists {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline

        return databaseRow.exists || passwordField.exists || chooseDifferentButton.exists
    }

    // MARK: - Database details sheet

    /// Opens Database Details from the unlocked vault's More menu.
    func openDatabaseDetailsFromVault(file: StaticString = #filePath, line: UInt = #line) {
        let more = app.buttons["vault.more"].firstMatch
        XCTAssertTrue(
            more.waitForExistence(timeout: Self.ciElementTimeout),
            "The vault's More menu was not visible",
            file: file,
            line: line
        )
        tapElement(more)
        let details = menuButton(identifier: "settings.button", label: "Database Details")
        XCTAssertTrue(
            details.waitForExistence(timeout: Self.ciElementTimeout),
            "The More menu did not offer Database Details",
            file: file,
            line: line
        )
        details.tap()
        XCTAssertTrue(
            app.buttons["database-details.close"].waitForExistence(timeout: Self.ciElementTimeout),
            "Database Details did not open",
            file: file,
            line: line
        )
    }

    /// Long-presses the row matching `name` to reveal the context menu, taps
    /// "Database Details", and waits for the details sheet to appear. Shared
    /// by `DatabaseListUITests` and `AutoFillStoreUITests`, which previously
    /// carried byte-identical private copies.
    func openDatabaseDetails(
        rowContaining name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let detailsAction = app.buttons["database-row.details"]
        for _ in 0..<4 where detailsAction.exists == false {
            let row = databaseRow(containing: name)
            if row.waitForExistence(timeout: 5) {
                row.press(forDuration: 1.2)
                if detailsAction.waitForExistence(timeout: 2) {
                    break
                }
            }
        }
        XCTAssertTrue(
            detailsAction.waitForExistence(timeout: 2),
            "Database Details context action was not visible for '\(name)'",
            file: file,
            line: line
        )
        tapElement(detailsAction)

        XCTAssertTrue(
            app.buttons["database-details.close"].waitForExistence(timeout: Self.ciElementTimeout),
            "Database details sheet did not appear",
            file: file,
            line: line
        )
    }

    /// The pages behind the Database Details hub. Every per-database control
    /// sits one push below the hub, so a test opens its page first.
    enum DatabaseDetailsPage: String {
        case general
        case autoFill = "autofill"
        case masterKey = "master-key"
        case encryption
        case cloudSync = "cloud-sync"
        case backups
    }

    func openDatabaseDetailsPage(
        _ page: DatabaseDetailsPage,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let link = app.descendants(matching: .any)
            .matching(identifier: "database-details.\(page.rawValue).link").firstMatch
        XCTAssertTrue(
            revealElement(link, in: scrollableContainer()),
            "Database Details had no '\(page.rawValue)' row",
            file: file,
            line: line
        )
        tapElement(link)

        let deadline = Date().addingTimeInterval(5)
        while isDatabaseDetailsHubShowing(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTAssertFalse(isDatabaseDetailsHubShowing(), "The '\(page.rawValue)' page did not open", file: file, line: line)
    }

    /// The system back button that can take a tap. The closed iPhone Duo's
    /// outer display moves it out of the navigation bar into a toolbar rail
    /// down the right edge, so it is found by identifier anywhere. On iOS 18
    /// built with Xcode 27.3 it has no identifier, only the previous screen's
    /// title: there it is the unnamed button at the bar's leading edge.
    func visibleBackButton() -> XCUIElement? {
        if let identified = app.buttons.matching(identifier: "BackButton").allElementsBoundByIndex
            .first(where: { isSafeToHitTest($0) }) {
            return identified
        }
        let otherLeadingLabels = Set(["Edit", "Cancel", "Save", "Done", "Close", "Show Sidebar", "Hide Sidebar"])
        for bar in app.navigationBars.allElementsBoundByIndex where hasUsableFrame(bar) {
            let leadingEdge = bar.frame.minX
            if let unnamed = bar.buttons.matching(NSPredicate(format: "identifier == ''")).allElementsBoundByIndex.first(where: {
                isSafeToHitTest($0)
                    && $0.frame.minX - leadingEdge < 24
                    && otherLeadingLabels.contains($0.label) == false
            }) {
                return unnamed
            }
        }
        return nil
    }

    func tapBackButton(file: StaticString = #filePath, line: UInt = #line) {
        let excludedIdentifiers = Set([
            "entry-list.add-entry",
            "lock.button",
            "sort.menu",
            "settings.button",
            "vault.more",
            "entry-detail.edit",
            "entry-edit.cancel",
            "entry-edit.save",
        ])
        let excludedLabels = Set(["Edit", "Cancel", "Save"])

        let deadline = Date().addingTimeInterval(5)
        repeat {
            if let backButton = visibleBackButton() {
                // By position: on iOS 18.6 the button can lose its identifier before a tap finds it again.
                let frame = backButton.frame
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: frame.midX, dy: frame.midY))
                    .tap()
                return
            }
            for navigationBar in app.navigationBars.allElementsBoundByIndex
            where navigationBar.exists && navigationBar.isHittable {
                if let backButton = navigationBar.buttons.allElementsBoundByIndex.first(where: {
                    $0.exists
                        && $0.isHittable
                        && excludedIdentifiers.contains($0.identifier) == false
                        && excludedLabels.contains($0.label) == false
                }) {
                    backButton.tap()
                    return
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        } while Date() < deadline

        XCTFail("Back button was not found", file: file, line: line)
    }

    /// iOS 27.0 keeps the hub's Close button in the tree under a pushed page,
    /// so only a hittable one means the hub is on screen.
    func isDatabaseDetailsHubShowing() -> Bool {
        let closeButton = app.buttons["database-details.close"]
        return closeButton.exists && hasOnScreenFrame(closeButton) && closeButton.isHittable
    }

    /// Pops any pushed page. The hub is the only screen with the Close button,
    /// and a pushed page's navigation bar holds nothing but its back button.
    func returnToDatabaseDetailsHub(file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while isDatabaseDetailsHubShowing() == false, Date() < deadline {
            let backButton = visibleBackButton() ?? app.navigationBars.allElementsBoundByIndex
                .filter { $0.exists && $0.isHittable }
                .flatMap { $0.buttons.allElementsBoundByIndex }
                .first { $0.exists && $0.identifier != "database-details.close" && $0.isHittable }
            backButton?.tap()
            let pollDeadline = Date().addingTimeInterval(2)
            while isDatabaseDetailsHubShowing() == false, Date() < pollDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            }
        }
        XCTAssertTrue(isDatabaseDetailsHubShowing(), "Did not return to the Database Details hub", file: file, line: line)
    }

    func closeDatabaseDetails(file: StaticString = #filePath, line: UInt = #line) {
        returnToDatabaseDetailsHub(file: file, line: line)
        let closeButton = app.buttons["database-details.close"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 5), "Close button was not visible", file: file, line: line)
        tapElement(closeButton)

        let deadline = Date().addingTimeInterval(10)
        while closeButton.exists, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTAssertFalse(closeButton.exists, "Database details sheet did not dismiss", file: file, line: line)
    }

    // MARK: - Switches

    /// Taps `toggle` until its raw `"1"`/`"0"` value matches `desiredValue`.
    /// Shared by `DatabaseListUITests` and `AutoFillStoreUITests`, which
    /// previously carried near-identical private copies that had drifted:
    /// the assertion message read "Expected AutoFill toggle to be ..." in one
    /// copy and the more generic "Expected toggle to be ..." in the other.
    /// `AutoFillStoreUITests` exercises this against several different
    /// toggles (the database-details sheet toggle and the Settings
    /// per-database toggles), so the generic message is the correct one for
    /// the shared helper.
    func setSwitch(
        _ toggle: XCUIElement,
        isOn desiredValue: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let desiredRawValue = desiredValue ? "1" : "0"
        let deadline = Date().addingTimeInterval(5)

        while (toggle.value as? String) != desiredRawValue, Date() < deadline {
            // A SwiftUI switch can expose the entire row as its accessibility frame.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: -20, dy: 0))
                .tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }

        XCTAssertEqual(
            toggle.value as? String,
            desiredRawValue,
            "Expected toggle to be \(desiredValue ? "on" : "off")",
            file: file,
            line: line
        )
    }

    func requireRegularWidthLayout(file: StaticString = #filePath, line: UInt = #line) throws {
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5), "App window did not appear", file: file, line: line)
        guard usesRegularWidthLayout else {
            throw XCTSkip("Requires a regular-width simulator destination")
        }
    }

    /// The app picks its layout by size class, never by device: an open
    /// iPhone Duo (669pt) is a phone with the iPad workspace, and the widest
    /// compact window, the closed Duo, is 466pt.
    var usesRegularWidthLayout: Bool {
        app.windows.firstMatch.frame.width >= 600
    }

    /// iPadOS can start an adaptive split view with its sidebar collapsed even
    /// at regular width. Use the system control only when it is offering to
    /// show the sidebar, preserving the app's automatic layout policy.
    /// The control can exist mid-transition with no activation point, and
    /// `isHittable` then raises an exception Swift cannot catch, so wait for an
    /// on-screen frame before hit-testing it.
    func revealSidebarIfNeeded(timeout: TimeInterval = 5) {
        let showSidebarButton = app.buttons.matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "ToggleSidebar", "Show Sidebar")
        ).firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            guard showSidebarButton.exists else { return }
            if hasOnScreenFrame(showSidebarButton), showSidebarButton.isHittable {
                showSidebarButton.tap()
                _ = showSidebarButton.waitForNonExistence(timeout: 2)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
    }

    @discardableResult
    func openFirstDatabaseFromListIfNeeded(
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        app.activate()
        _ = app.wait(for: .runningForeground, timeout: timeout)

        let passwordField = app.secureTextFields["unlock.password.field"]
        if passwordField.waitForExistence(timeout: 1) {
            return true
        }

        revealSidebarIfNeeded()

        let databaseRowQuery = app.buttons.matching(identifier: "database.row")
        let databaseRow = databaseRowQuery.firstMatch
        let databaseCell = app.cells.firstMatch
        let listDeadline = Date().addingTimeInterval(timeout)
        while !databaseRow.exists && !databaseCell.exists && Date() < listDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        XCTAssertTrue(
            databaseRow.exists || databaseCell.exists,
            "Database list did not appear",
            file: file,
            line: line
        )

        let rowCandidates: [XCUIElement] = [databaseRow, databaseCell]

        // Prefer a normally hittable row, but fall back to a coordinate tap when
        // XCTest exposes the row before it reports as hittable.
        let hittableDeadline = Date().addingTimeInterval(timeout)
        var hittableRow: XCUIElement?
        while hittableRow == nil, Date() < hittableDeadline {
            hittableRow = databaseRowQuery.allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable })
                ?? rowCandidates.first(where: { $0.exists && $0.isHittable })
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        let tapTarget: XCUIElement
        if let hittableRow {
            tapTarget = hittableRow
        } else {
            guard let fallbackRow = rowCandidates.first(where: { $0.exists }) else {
                XCTFail("Database row was not visible", file: file, line: line)
                return false
            }
            tapTarget = fallbackRow
        }

        let tapSequence = [tapTarget, databaseRow, databaseCell]
        for _ in 0..<3 {
            app.activate()
            for candidate in tapSequence where candidate.exists {
                if candidate.isHittable {
                    candidate.tap()
                } else {
                    XCTAssertGreaterThan(candidate.frame.width, 0, "Database row frame was empty", file: file, line: line)
                    XCTAssertGreaterThan(candidate.frame.height, 0, "Database row frame was empty", file: file, line: line)
                    let isDatabaseRow = candidate.identifier == "database.row"
                    let offset = isDatabaseRow
                        ? CGVector(dx: 0.2, dy: 0.5)
                        : CGVector(dx: 0.5, dy: 0.5)
                    candidate.coordinate(withNormalizedOffset: offset).tap()
                }

                if passwordField.waitForExistence(timeout: 3) {
                    return true
                }
            }

            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }

        XCTAssertTrue(
            passwordField.waitForExistence(timeout: 1),
            "Password field did not appear after opening the database",
            file: file,
            line: line
        )
        return passwordField.exists
    }

    func scrollableContainer() -> XCUIElement? {
        frontmostContainer()
    }

    /// Returns the frontmost (hittable) list/scroll container, preferring
    /// the one in a presented sheet over background views.
    private func frontmostContainer() -> XCUIElement? {
        candidateScrollableContainers().first
    }

    private func candidateScrollableContainers() -> [XCUIElement] {
        let types: [XCUIElement.ElementType] = [.collectionView, .table, .scrollView]
        var candidates: [XCUIElement] = []

        for type in types {
            for element in app.descendants(matching: type).allElementsBoundByIndex
            where isSafeToHitTest(element) {
                candidates.append(element)
            }
        }

        if candidates.isEmpty == false {
            return candidates.sorted(by: preferredContainerOrder)
        }

        // Fall back to any existing container
        for type in types {
            let existing = app.descendants(matching: type).allElementsBoundByIndex.filter {
                $0.exists && hasUsableFrame($0)
            }
            if existing.isEmpty == false {
                return existing.sorted(by: preferredContainerOrder)
            }
        }

        return []
    }

    private func preferredContainerOrder(_ lhs: XCUIElement, _ rhs: XCUIElement) -> Bool {
        let leftArea = lhs.frame.width * lhs.frame.height
        let rightArea = rhs.frame.width * rhs.frame.height

        if leftArea != rightArea {
            return leftArea > rightArea
        }

        if lhs.frame.minX != rhs.frame.minX {
            return lhs.frame.minX > rhs.frame.minX
        }

        return lhs.frame.minY < rhs.frame.minY
    }

    @discardableResult
    func revealElement(
        _ element: XCUIElement,
        in container: XCUIElement? = nil,
        direction: SwipeDirection = .up,
        maxSwipes: Int = 6
    ) -> Bool {
        if isSafeToHitTest(element) {
            return true
        }

        let scroller = container.flatMap { $0.exists ? $0 : nil } ?? app!

        func swipe(_ direction: SwipeDirection) {
            switch direction {
            case .up:
                scroller.swipeUp()
            case .down:
                scroller.swipeDown()
            }
        }

        if element.waitForExistence(timeout: 1), isSafeToHitTest(element) {
            return true
        }

        for _ in 0..<maxSwipes {
            swipe(direction)

            if element.waitForExistence(timeout: 1), isSafeToHitTest(element) {
                return true
            }
        }

        // On a short screen a row can come to rest under the navigation bar:
        // it exists with a valid frame but is not hittable, and swiping further
        // the same way only walks it off the top. Sweep back the other way,
        // far enough to cover the overshoot as well as the original distance.
        let reverse: SwipeDirection = direction == .up ? .down : .up
        for _ in 0..<(maxSwipes * 2) {
            swipe(reverse)

            if element.waitForExistence(timeout: 1), isSafeToHitTest(element) {
                return true
            }
        }

        return element.exists
    }

    /// Brings the group list's search field on screen, focuses it, and returns
    /// it. The field sits above the first row, so a list that has already been
    /// scrolled needs a swipe back down before the field exists at all.
    func activateSearchField(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let searchField = app.searchFields["Search entries"].firstMatch
        if searchField.waitForExistence(timeout: 1) == false,
           app.expandCollapsedSearch() == false || searchField.waitForExistence(timeout: 2) == false,
           let container = scrollableContainer() {
            container.swipeDown()
        }

        XCTAssertTrue(
            searchField.waitForExistence(timeout: Self.ciElementTimeout),
            "Search field was not visible",
            file: file,
            line: line
        )
        if searchField.isHittable == false {
            _ = revealElement(searchField, in: scrollableContainer(), direction: .down, maxSwipes: 2)
        }
        XCTAssertTrue(
            focusFieldForTyping(searchField),
            "Search field did not receive keyboard focus",
            file: file,
            line: line
        )
        return searchField
    }

    /// Empties the query. The clear button is preferred, but it can be reported
    /// as existing while parked off screen, and its tap can be swallowed while
    /// the list settles — so the value is re-read and deleted key by key when
    /// anything is left behind.
    func clearSearchField(
        _ searchField: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let clearButton = searchField.buttons["Clear text"]
        if clearButton.exists, hasOnScreenFrame(clearButton), clearButton.isHittable {
            clearButton.tap()
        }

        let currentValue = (searchField.value as? String) ?? ""
        guard currentValue.isEmpty == false, currentValue != "Search entries" else {
            return
        }

        XCTAssertTrue(
            focusFieldForTyping(searchField),
            "Search field did not receive keyboard focus before clearing",
            file: file,
            line: line
        )
        searchField.typeText(
            String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count)
        )
    }

    /// Types a query into the group list's search field and waits for the
    /// results to render. They replace the group list in place rather than
    /// pushing a screen of their own.
    func searchForEntries(
        matching query: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let searchField = activateSearchField(file: file, line: line)
        searchField.typeText(query)

        XCTAssertTrue(
            app.staticTexts["search.results.count"].waitForExistence(timeout: Self.ciElementTimeout),
            "Search results did not appear for '\(query)'",
            file: file,
            line: line
        )
    }

    /// Empties the query so the group list replaces the results, then waits for
    /// a group row rather than assuming the swap has landed.
    func dismissSearch(file: StaticString = #filePath, line: UInt = #line) {
        let searchField = app.searchFields["Search entries"].firstMatch
        guard searchField.waitForExistence(timeout: Self.ciElementTimeout) else {
            XCTFail("Search field was gone before it could be cleared", file: file, line: line)
            return
        }

        clearSearchField(searchField)

        let anyGroupRow = app.descendants(matching: .any).matching(identifier: "group.navlink").firstMatch
        XCTAssertTrue(
            anyGroupRow.waitForExistence(timeout: Self.ciElementTimeout),
            "Group list did not come back after clearing the search query",
            file: file,
            line: line
        )
    }

    /// `revealElement` plus a scroll that lifts a row out from under the bottom
    /// search bar, which covers the last rows while XCUITest still reports
    /// them hittable. The bar's top is read from the search field itself.
    @discardableResult
    func revealRow(_ element: XCUIElement) -> Bool {
        guard revealElement(element) else { return false }
        let searchField = app.searchFields.firstMatch
        let window = app.windows.firstMatch
        for _ in 0..<3 {
            guard let rowFrame = try? element.snapshot().frame,
                  let fieldFrame = try? searchField.snapshot().frame,
                  let windowFrame = try? window.snapshot().frame,
                  fieldFrame.minY > windowFrame.midY,
                  rowFrame.maxY > fieldFrame.minY else { return true }
            // Dragged from just above the bar, which sits higher while the
            // keyboard is up, so the drag always lands on the list.
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: windowFrame.midX, dy: fieldFrame.minY - 30))
            let end = origin.withOffset(CGVector(dx: windowFrame.midX, dy: max(windowFrame.minY + 120, fieldFrame.minY - 260)))
            start.press(forDuration: 0.05, thenDragTo: end)
            guard element.waitForExistence(timeout: 1) else { return false }
        }
        return isSafeToHitTest(element)
    }

    /// Reads the frame from a snapshot rather than `element.frame`. Querying an
    /// index-bound element re-resolves it, and a container that goes away
    /// between the query and the access raises an Objective-C exception Swift
    /// cannot catch; `snapshot()` reports the same miss as a Swift error.
    func hasUsableFrame(_ element: XCUIElement) -> Bool {
        guard let frame = try? element.snapshot().frame else { return false }
        return isUsable(frame)
    }

    func hasOnScreenFrame(_ element: XCUIElement) -> Bool {
        guard let frame = try? element.snapshot().frame, isUsable(frame),
              let windowFrame = try? app.windows.firstMatch.snapshot().frame
        else { return false }
        return windowFrame.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    private func isUsable(_ frame: CGRect) -> Bool {
        frame.minX.isFinite
            && frame.minY.isFinite
            && frame.width.isFinite
            && frame.height.isFinite
            && frame.width > 0
            && frame.height > 0
    }

    private func isSafeToHitTest(_ element: XCUIElement) -> Bool {
        guard element.exists, waitForFrameToSettle(element),
              let frame = try? element.snapshot().frame,
              let windowFrame = try? app.windows.firstMatch.snapshot().frame,
              windowFrame.intersects(frame) else { return false }
        return element.isHittable
    }

    /// `isHittable` fails the test outright, rather than returning false, for a row that is off screen
    /// or caught while a dismissing sheet still moves the list. Waits until two reads agree.
    private func waitForFrameToSettle(_ element: XCUIElement) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        var previous: CGRect?
        repeat {
            let frame = try? element.snapshot().frame
            if let frame, isUsable(frame), frame == previous { return true }
            previous = frame
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return hasUsableFrame(element)
    }

    /// iOS 27 drops accessibility identifiers from buttons inside a `Section`
    /// of a SwiftUI `Menu` (the labels survive, and direct menu children keep
    /// their identifiers), so menu items are matched by identifier or label.
    func menuButton(identifier: String, label: String) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "identifier == %@ OR label == %@", identifier, label)
        ).firstMatch
    }

    /// Flips Protect Field in the editor's custom-field row menu on iOS.
    func toggleCustomFieldProtection(
        at index: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let menu = app.buttons["entry-edit.custom-field.menu.\(index)"]
        XCTAssertTrue(revealElement(menu), "Custom field menu was not reachable", file: file, line: line)
        tapElement(menu)
        let protect = menuButton(identifier: "entry-edit.custom-field.protection.\(index)", label: "Protect Field")
        XCTAssertTrue(protect.waitForExistence(timeout: 5), "Protect Field did not appear", file: file, line: line)
        protect.tap()
    }

    /// A list the vault shows: the root's groups, or a collection opened from
    /// a root tile. `rawValue` is the tile's identifier suffix and `label` the
    /// collection screen's title.
    enum DatabaseView: String {
        case groups
        case allEntries
        case verificationCodes
        case tags
        case recycleBin

        var label: String {
            switch self {
            case .groups: "Groups"
            case .allEntries: "All Entries"
            case .verificationCodes: "Verification Codes"
            case .tags: "Tags"
            case .recycleBin: "Recycle Bin"
            }
        }
    }

    /// Shows `view`: the vault root for Groups, otherwise the screen its root
    /// tile opens.
    func selectDatabaseView(_ view: DatabaseView, file: StaticString = #filePath, line: UInt = #line) {
        returnToVaultRoot(file: file, line: line)

        if view != .groups {
            let tile = homeTile(view)
            XCTAssertTrue(
                revealElement(tile, in: scrollableContainer(), direction: .down),
                "Vault root did not offer the '\(view.label)' tile",
                file: file,
                line: line
            )
            tapElement(tile)
        }

        XCTAssertTrue(
            waitForDatabaseView(view),
            "The vault did not show '\(view.label)'",
            file: file,
            line: line
        )
    }

    /// Whether the vault shows `view`: the root's tiles for Groups, the
    /// collection's navigation bar otherwise.
    func waitForDatabaseView(_ view: DatabaseView, timeout: TimeInterval = KeeForgeUITestCase.ciElementTimeout) -> Bool {
        guard view == .groups else {
            return app.navigationBars[view.label].waitForExistence(timeout: timeout)
        }
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if isShowingVaultRoot() {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        return isShowingVaultRoot()
    }

    /// The root's tiles stay in the tree under a pushed screen, so being
    /// there means a tile can take a tap, not just that one exists.
    private func isShowingVaultRoot() -> Bool {
        isSafeToHitTest(homeTile(.allEntries))
    }

    private func homeTile(_ view: DatabaseView) -> XCUIElement {
        app.buttons["home-tile.\(view.rawValue)"].firstMatch
    }

    /// Ends any search and walks back to the vault root.
    private func returnToVaultRoot(file: StaticString, line: UInt) {
        // A focused search field covers the root, even with its query cleared;
        // iOS 26 ends the search with Close, earlier releases with Cancel.
        let endSearchButton = app.buttons.matching(
            NSPredicate(format: "label IN %@", ["Close", "Cancel"])
        ).firstMatch
        if endSearchButton.exists, endSearchButton.isHittable {
            endSearchButton.tap()
        }

        for _ in 0..<6 {
            if waitForDatabaseView(.groups, timeout: 1) {
                return
            }
            // At a scrolled root the back button would leave the vault.
            guard let backButton = visibleBackButton(), backButton.label != "Databases" else { break }
            backButton.tap()
        }
        XCTAssertTrue(
            revealElement(homeTile(.allEntries), in: scrollableContainer(), direction: .down),
            "Could not return to the vault root",
            file: file,
            line: line
        )
    }

    @discardableResult
    func waitForDocumentPicker(timeout: TimeInterval = 15) -> Bool {
        let browseNav = app.navigationBars.matching(
            NSPredicate(format: "label CONTAINS[c] 'Browse' OR label CONTAINS[c] 'Recents'")
        ).firstMatch
        let browseButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'Browse' OR label CONTAINS[c] 'Recents'")
        ).firstMatch
        let cancelButton = app.buttons["Cancel"]
        let doneButton = app.buttons["Done"]
        let documentManager = app.otherElements.matching(
            NSPredicate(format: "identifier CONTAINS[c] 'Document' OR label CONTAINS[c] 'Browse' OR label CONTAINS[c] 'Recents'")
        ).firstMatch

        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if browseNav.exists || browseButton.exists || cancelButton.exists || doneButton.exists || documentManager.exists {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline

        return false
    }

    private func currentListContainer() -> XCUIElement? {
        frontmostContainer()
    }

    private func firstHittableNavigationLink(identifier: String) -> XCUIElement? {
        app.descendants(matching: .any)
            .matching(identifier: identifier)
            .allElementsBoundByIndex
            .filter { $0.exists && $0.isHittable }
            .sorted { lhs, rhs in
                if lhs.frame.minX != rhs.frame.minX {
                    return lhs.frame.minX > rhs.frame.minX
                }
                return lhs.frame.minY < rhs.frame.minY
            }
            .first
    }

    private func waitForHittableNavigationLink(identifier: String, timeout: TimeInterval) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let element = firstHittableNavigationLink(identifier: identifier) {
                return element
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline

        return nil
    }

    private func tryRevealEntryInCurrentList() -> XCUIElement? {
        guard let container = currentListContainer(), container.exists else {
            return nil
        }

        for _ in 0..<2 {
            container.swipeUp()
            if let entry = firstHittableNavigationLink(identifier: "entry.navlink") {
                return entry
            }
        }

        for _ in 0..<2 {
            container.swipeDown()
            if let entry = firstHittableNavigationLink(identifier: "entry.navlink") {
                return entry
            }
        }

        return nil
    }

    /// Find a non-empty group to tap. Prefers groups whose label contains a non-zero entry count.
    private func findNonEmptyGroup(timeout: TimeInterval = 3) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let groups = app.descendants(matching: .any).matching(identifier: "group.navlink")
                .allElementsBoundByIndex
                .filter { $0.exists && $0.isHittable }
                .sorted { lhs, rhs in
                    if lhs.frame.minX != rhs.frame.minX {
                        return lhs.frame.minX > rhs.frame.minX
                    }
                    return lhs.frame.minY < rhs.frame.minY
                }
            // Prefer groups that don't say "0 entries"
            if let nonEmpty = groups.first(where: { !$0.label.contains("0 entries") }) {
                return nonEmpty
            }
            // Fall back to any group
            if let any = groups.first {
                return any
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return nil
    }

    func firstVisibleEntryLabel(navigatingGroups maxDepth: Int = 8) -> String? {
        for _ in 0..<maxDepth {
            if let entry = waitForHittableNavigationLink(identifier: "entry.navlink", timeout: 3) {
                return normalizedEntryTitle(from: entry.label)
            }

            if let entry = tryRevealEntryInCurrentList() {
                return normalizedEntryTitle(from: entry.label)
            }

            if let group = findNonEmptyGroup() {
                group.tap()
                continue
            }

            return nil
        }

        return nil
    }

    private func normalizedEntryTitle(from rawLabel: String) -> String {
        let title = rawLabel
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty {
            return title
        }
        return rawLabel
    }
}

extension XCUIApplication {
    /// The closed iPhone Duo's outer display collapses `.searchable` into a
    /// Search button in the toolbar rail; the field exists only once it is
    /// tapped. Returns whether there was such a button to tap.
    @discardableResult
    func expandCollapsedSearch() -> Bool {
        let searchButton = toolbars.buttons["Search"].firstMatch
        guard searchButton.exists, searchButton.isHittable else { return false }
        searchButton.tap()
        return true
    }
}
