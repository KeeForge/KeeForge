import XCTest

// Enrollment coverage for the entry editor's One-Time Password section and
// the incoming `otpauth://` destination sheet. Camera scanning cannot be
// driven by XCUITest (no simulator camera), and URI parsing is unit-tested
// (`OneTimeCodes` package `OTPAuthURITests`, `EntryEditViewModelTests`,
// `TOTPEnrollmentViewModelTests`); these classes prove the UI wiring only.
@MainActor
class TOTPEnrollmentUITestCase: UnlockedDatabaseUITestCase {
    // `autofill-union.kdbx`'s "Union Bank" and "Union Shop" entries carry no
    // TOTP (only "Union News" does); shares `test.kdbx`'s password, which the
    // default `unlockSuccessfully()` uses. See `TestFixtures/README.md`.
    override var databaseFixtureName: String { "autofill-union" }

    func openEditor(file: StaticString = #filePath, line: UInt = #line) {
        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(
            editButton.waitForExistence(timeout: 5),
            "Edit button was not visible",
            file: file,
            line: line
        )
        tapElement(editButton)

        // Container lookups hit-test every list on screen, and a list leaving
        // during the push can drop to a zero frame between the frame check and
        // the hit test. Wait until the detail is gone and the form is laid out.
        let titleField = app.textFields["entry-edit.title-field"]
        let deadline = Date().addingTimeInterval(10)
        var isReady = false
        repeat {
            isReady = editButton.exists == false
                && app.buttons["entry-edit.save"].exists
                && hasUsableFrame(titleField)
            if isReady { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        XCTAssertTrue(isReady, "Entry editor did not finish opening", file: file, line: line)
    }

    func assertDetailRendersCode(
        digits: Int,
        codeIdentifier: String = "entry.totp.code",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let totpCode = app.staticTexts[codeIdentifier]
        XCTAssertTrue(
            revealElement(totpCode, in: scrollableContainer()),
            "TOTP code '\(codeIdentifier)' was not visible",
            file: file,
            line: line
        )

        let code = totpCode.label
        XCTAssertEqual(
            code.count,
            digits,
            "Expected a \(digits)-digit TOTP code, got '\(code)'",
            file: file,
            line: line
        )
        XCTAssertTrue(
            code.allSatisfy(\.isNumber),
            "Expected TOTP code to be numeric, got '\(code)'",
            file: file,
            line: line
        )
    }

    func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.exists == false {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline

        return element.exists == false
    }

    func saveEditorAndWaitForDismissal(file: StaticString = #filePath, line: UInt = #line) {
        let saveButton = app.buttons["entry-edit.save"]
        XCTAssertTrue(
            saveButton.waitForExistence(timeout: 5),
            "Entry editor save button was not visible",
            file: file,
            line: line
        )
        tapElement(saveButton)
        XCTAssertTrue(
            waitForDisappearance(of: saveButton),
            "Entry editor did not dismiss after save",
            file: file,
            line: line
        )
    }
}

// Editor-path enrollment: manual setup key, pasted setup link, and removal.
@MainActor
final class TOTPEnrollmentUITests: TOTPEnrollmentUITestCase {
    func testManualSetupKeyEnrollmentRendersCodeInDetail() {
        unlockSuccessfully()
        openFixtureEntry(groupName: "Union", entryName: "Union Bank")
        openEditor()

        let enterKeyButton = app.buttons["entry-edit.totp.enter-key"]
        XCTAssertTrue(
            revealElement(enterKeyButton, in: scrollableContainer()),
            "Enter Setup Key button was not visible"
        )
        tapElement(enterKeyButton)

        // Edit mode starts the secret concealed; reveal it so typing targets a
        // plain text field. The simulator has no passcode or enrolled
        // biometrics, so the device-owner gate falls through to a plain reveal.
        let visibilityButton = app.buttons["entry-edit.totp.secret-visibility-button"]
        XCTAssertTrue(
            revealElement(visibilityButton, in: scrollableContainer()),
            "TOTP secret visibility toggle was not visible"
        )
        tapElement(visibilityButton)

        let secretField = app.textFields["entry-edit.totp.secret-field"]
        XCTAssertTrue(
            revealElement(secretField, in: scrollableContainer()),
            "TOTP secret field was not visible"
        )
        replaceText(in: secretField, with: "JBSWY3DPEHPK3PXP")
        assertDetailRendersCode(digits: 6, codeIdentifier: "entry-edit.totp.preview-code")

        saveEditorAndWaitForDismissal()
        assertDetailRendersCode(digits: 6)
    }

    func testSetupLinkEnrollmentAppliesConfigurationAndRendersCode() {
        unlockSuccessfully()
        openFixtureEntry(groupName: "Union", entryName: "Union Shop")
        openEditor()

        let enterLinkButton = app.buttons["entry-edit.totp.enter-link"]
        XCTAssertTrue(
            revealElement(enterLinkButton, in: scrollableContainer()),
            "Enter Setup Link button was not visible"
        )
        tapElement(enterLinkButton)

        let linkField = app.textFields["entry-edit.totp.link-field"]
        XCTAssertTrue(linkField.waitForExistence(timeout: 5), "Setup link field was not visible")
        replaceText(
            in: linkField,
            with: "otpauth://totp/Example:alice@example.com?secret=JBSWY3DPEHPK3PXP&issuer=Example&digits=8&period=45"
        )

        let applyButton = app.buttons["entry-edit.totp.link-apply"]
        XCTAssertTrue(applyButton.waitForExistence(timeout: 5), "Apply button was not visible")
        tapElement(applyButton)
        XCTAssertTrue(
            waitForDisappearance(of: linkField),
            "Setup link sheet did not dismiss after a valid link"
        )

        // The applied link's non-default configuration lands in the form.
        let periodField = app.textFields["entry-edit.totp.period-field"]
        XCTAssertTrue(
            revealElement(periodField, in: scrollableContainer()),
            "TOTP period field was not visible after applying the link"
        )
        XCTAssertEqual(
            periodField.value as? String,
            "45",
            "Applied setup link's period was not reflected in the form"
        )
        // The code is there to verify with the service before saving.
        assertDetailRendersCode(digits: 8, codeIdentifier: "entry-edit.totp.preview-code")

        saveEditorAndWaitForDismissal()
        assertDetailRendersCode(digits: 8)
    }

    func testSetupLinkRejectsInvalidLinkInlineAndCancelLeavesEntryUnchanged() {
        unlockSuccessfully()
        openFixtureEntry(groupName: "Union", entryName: "Union Bank")
        openEditor()

        let enterLinkButton = app.buttons["entry-edit.totp.enter-link"]
        XCTAssertTrue(
            revealElement(enterLinkButton, in: scrollableContainer()),
            "Enter Setup Link button was not visible"
        )
        tapElement(enterLinkButton)

        let linkField = app.textFields["entry-edit.totp.link-field"]
        XCTAssertTrue(linkField.waitForExistence(timeout: 5), "Setup link field was not visible")
        replaceText(in: linkField, with: "https://example.com/not-a-setup-link")

        let applyButton = app.buttons["entry-edit.totp.link-apply"]
        XCTAssertTrue(applyButton.waitForExistence(timeout: 5), "Apply button was not visible")
        tapElement(applyButton)

        let inlineError = app.staticTexts["entry-edit.totp.link-error"]
        XCTAssertTrue(
            inlineError.waitForExistence(timeout: 5),
            "Invalid setup link did not surface the inline error"
        )
        XCTAssertTrue(linkField.exists, "Setup link sheet dismissed despite the invalid link")

        let cancelButton = app.buttons["entry-edit.totp.link-cancel"]
        tapElement(cancelButton)
        XCTAssertTrue(
            waitForDisappearance(of: linkField),
            "Setup link sheet did not dismiss on cancel"
        )

        // Nothing was applied: the entry paths are still offered and the
        // pristine editor cancels without a discard prompt.
        let enterKeyButton = app.buttons["entry-edit.totp.enter-key"]
        XCTAssertTrue(
            revealElement(enterKeyButton, in: scrollableContainer()),
            "TOTP entry paths were not offered after cancelling the link sheet"
        )
        let editorCancel = app.buttons["entry-edit.cancel"]
        tapElement(editorCancel)
        XCTAssertTrue(
            waitForDisappearance(of: editorCancel),
            "Editor did not dismiss cleanly after a cancelled link sheet"
        )
    }

    func testRemoveVerificationCodeClearsDetail() {
        unlockSuccessfully()
        openFixtureEntry(groupName: "Union", entryName: "Union News")
        assertDetailRendersCode(digits: 6)

        let copyButton = app.buttons["entry.copy.totp"]
        XCTAssertTrue(
            revealElement(copyButton, in: scrollableContainer()),
            "TOTP copy control was not visible"
        )
        XCTAssertTrue(copyButton.isHittable, "TOTP copy control should be hittable")

        openEditor()

        let removeButton = app.buttons["entry-edit.totp.remove"]
        XCTAssertTrue(
            revealElement(removeButton, in: scrollableContainer()),
            "Remove Verification Code button was not visible"
        )
        tapElement(removeButton)

        let removeConfirm = app.buttons["entry-edit.totp.remove-confirm"].firstMatch
        XCTAssertTrue(
            removeConfirm.waitForExistence(timeout: 5),
            "Remove confirmation was not presented"
        )
        tapElement(removeConfirm)

        // The configuration rows give way to the entry paths again.
        let enterKeyButton = app.buttons["entry-edit.totp.enter-key"]
        XCTAssertTrue(
            revealElement(enterKeyButton, in: scrollableContainer()),
            "TOTP entry paths did not return after removal"
        )

        saveEditorAndWaitForDismissal()

        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5), "Entry detail was not visible after save")
        XCTAssertFalse(
            app.staticTexts["entry.totp.code"].exists,
            "TOTP code still rendered in entry detail after removal"
        )
    }

    // #111: the search results stay up underneath the entry, so going back
    // must show the edited entry's code indicator without re-running the query.
    func testAddingCodeFromSearchResultShowsIndicatorAfterGoingBack() {
        unlockSuccessfully()
        searchForEntries(matching: "Union Bank")
        XCTAssertFalse(
            searchResultShowsCodeIndicator(named: "Union Bank"),
            "Union Bank showed a code indicator before one was added"
        )
        tapElement(searchResult(named: "Union Bank"))
        openEditor()

        let enterKeyButton = app.buttons["entry-edit.totp.enter-key"]
        XCTAssertTrue(
            revealElement(enterKeyButton, in: scrollableContainer()),
            "Enter Setup Key button was not visible"
        )
        tapElement(enterKeyButton)
        let visibilityButton = app.buttons["entry-edit.totp.secret-visibility-button"]
        XCTAssertTrue(
            revealElement(visibilityButton, in: scrollableContainer()),
            "TOTP secret visibility toggle was not visible"
        )
        tapElement(visibilityButton)
        let secretField = app.textFields["entry-edit.totp.secret-field"]
        XCTAssertTrue(
            revealElement(secretField, in: scrollableContainer()),
            "TOTP secret field was not visible"
        )
        replaceText(in: secretField, with: "JBSWY3DPEHPK3PXP")
        saveEditorAndWaitForDismissal()

        goBackToSearchResults()
        XCTAssertTrue(
            searchResultShowsCodeIndicator(named: "Union Bank"),
            "The search result did not show the code indicator after a code was added"
        )
    }

    func testRemovingCodeFromSearchResultHidesIndicatorAfterGoingBack() {
        unlockSuccessfully()
        searchForEntries(matching: "Union News")
        XCTAssertTrue(
            searchResultShowsCodeIndicator(named: "Union News"),
            "Union News did not show its code indicator before the removal"
        )
        tapElement(searchResult(named: "Union News"))
        openEditor()

        let removeButton = app.buttons["entry-edit.totp.remove"]
        XCTAssertTrue(
            revealElement(removeButton, in: scrollableContainer()),
            "Remove Verification Code button was not visible"
        )
        tapElement(removeButton)
        let removeConfirm = app.buttons["entry-edit.totp.remove-confirm"].firstMatch
        XCTAssertTrue(
            removeConfirm.waitForExistence(timeout: 5),
            "Remove confirmation was not presented"
        )
        tapElement(removeConfirm)
        saveEditorAndWaitForDismissal()

        goBackToSearchResults()
        XCTAssertFalse(
            searchResultShowsCodeIndicator(named: "Union News"),
            "The search result still showed the code indicator after the code was removed"
        )
    }

    private func goBackToSearchResults(file: StaticString = #filePath, line: UInt = #line) {
        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5), "Entry detail was not visible", file: file, line: line)
        guard let backButton = app.navigationBars.buttons.allElementsBoundByIndex.first(where: {
            $0.exists && $0.isHittable && $0.identifier != "lock.button" && $0.identifier != "entry-detail.edit"
        }) else {
            return XCTFail("Entry detail had no back button", file: file, line: line)
        }
        backButton.tap()
        XCTAssertTrue(
            waitForDisappearance(of: editButton),
            "Going back did not leave the entry detail",
            file: file,
            line: line
        )
        XCTAssertTrue(
            app.staticTexts["search.results.count"].waitForExistence(timeout: Self.ciElementTimeout),
            "Going back did not return to the search results",
            file: file,
            line: line
        )
    }

    private func searchResultShowsCodeIndicator(
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let row = searchResult(named: name)
        guard row.waitForExistence(timeout: Self.ciElementTimeout) else {
            XCTFail("'\(name)' was not in the search results", file: file, line: line)
            return false
        }
        return row.descendants(matching: .any)["entry-row.totp"].exists
            || row.label.localizedCaseInsensitiveContains("Has a verification code")
    }
}

// Incoming `otpauth://` deep links: the destination sheet KeeForge presents
// when a setup link is opened from outside the app (Safari, the iOS
// "Set Up Codes In" integration). XCUITest cannot hand a URL to a running
// unlocked session: `XCUIDevice.shared.system.open` routes to the simulator's
// *default* code-setup app (Apple Passwords; only changeable in the Settings
// app), and `XCUIApplication.open(_:)` relaunches the app to deliver the URL
// (verified empirically — the app pid changes), discarding the in-memory
// session. Every flow here therefore goes through the launched-with-URL park
// path: the unlock-needed alert, unlock, and the promoted destination sheet.
// The direct-present branch (a link arriving while a session is already
// unlocked and the app stays running) and system-default routing are manual
// device checks.
@MainActor
final class TOTPEnrollmentDeepLinkUITests: TOTPEnrollmentUITestCase {
    override func configureLaunch(app: XCUIApplication) throws {
        try super.configureLaunch(app: app)
        if name.contains("ReadOnly") {
            app.launchEnvironment["UI_TEST_DATABASE_READ_ONLY"] = "1"
        }
    }

    private func openOTPAuthURL(_ string: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let url = URL(string: string) else {
            XCTFail("Malformed test URL: \(string)", file: file, line: line)
            return
        }
        app.open(url)
    }

    /// Opens an enrollment link (relaunching the app), acknowledges the
    /// unlock-needed alert, unlocks, and waits for the parked enrollment to
    /// promote onto the destination sheet.
    private func openEnrollmentLinkAndUnlock(
        _ string: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        openOTPAuthURL(string, file: file, line: line)

        let unlockAlert = app.alerts["Unlock a Database"]
        XCTAssertTrue(
            unlockAlert.waitForExistence(timeout: KeeForgeUITestCase.ciElementTimeout),
            "The unlock-needed alert did not appear for the enrollment link",
            file: file,
            line: line
        )
        tapElement(unlockAlert.buttons["OK"])

        unlockSuccessfully(file: file, line: line)
        waitForDestinationSheet(file: file, line: line)
    }

    private func waitForDestinationSheet(file: StaticString = #filePath, line: UInt = #line) {
        let titleBar = app.navigationBars["Add Verification Code"]
        XCTAssertTrue(
            titleBar.waitForExistence(timeout: KeeForgeUITestCase.ciElementTimeout),
            "TOTP enrollment destination sheet did not appear",
            file: file,
            line: line
        )
    }

    private func enrollmentEntryRow(titled title: String) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH 'totp-enroll.entry.' AND label CONTAINS[c] %@",
                title
            )
        ).firstMatch
    }

    /// Saving inside the enrollment sheet dismisses the editor and the sheet
    /// together; navigation queries fired while the sheet is still animating
    /// out can bind its dying rows (hittability checks on them throw), so
    /// wait for the sheet to be fully gone before touching the vault UI.
    /// With Choose Group pushed the sheet's bar no longer reads "Add Verification Code", so wait
    /// for every chooser control: a group button still animating out has no hit point, and a
    /// later row lookup that matches it throws instead of skipping it.
    private func waitForDestinationSheetGone(file: StaticString = #filePath, line: UInt = #line) {
        let chooserControl = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'totp-enroll.'")
        ).firstMatch
        XCTAssertTrue(
            waitForDisappearance(of: app.navigationBars["Add Verification Code"])
                && waitForDisappearance(of: app.navigationBars["Choose Group"])
                && waitForDisappearance(of: chooserControl),
            "Destination sheet did not dismiss after the editor completed",
            file: file,
            line: line
        )
    }

    private func dismissDestinationSheet(file: StaticString = #filePath, line: UInt = #line) {
        let cancelButton = app.buttons["totp-enroll.cancel"]
        XCTAssertTrue(
            cancelButton.waitForExistence(timeout: 5),
            "Destination sheet cancel button was not visible",
            file: file,
            line: line
        )
        tapElement(cancelButton)
        XCTAssertTrue(
            waitForDisappearance(of: cancelButton),
            "Destination sheet did not dismiss on cancel",
            file: file,
            line: line
        )
    }

    func testDeepLinkAttachesCodeToExistingEntry() {
        openEnrollmentLinkAndUnlock("otpauth://totp/UnionBank:teller@unionbank-fixture.net?secret=JBSWY3DPEHPK3PXP&issuer=UnionBank")

        let bankRow = enrollmentEntryRow(titled: "Union Bank")
        XCTAssertTrue(
            revealElement(bankRow, in: scrollableContainer()),
            "Union Bank candidate row was not visible"
        )
        tapElement(bankRow)

        // No existing code on Union Bank, so the editor opens directly with
        // the link applied.
        saveEditorAndWaitForDismissal()
        waitForDestinationSheetGone()

        openFixtureEntry(groupName: "Union", entryName: "Union Bank")
        assertDetailRendersCode(digits: 6)
    }

    func testDeepLinkAsksBeforeReplacingExistingCodeAndEditorCancelReturnsToSheet() {
        openEnrollmentLinkAndUnlock("otpauth://totp/UnionNews:reader@union-news-fixture.org?secret=JBSWY3DPEHPK3PXP&issuer=UnionNews")

        // Union News already carries a code, so picking it must confirm first.
        let newsRow = enrollmentEntryRow(titled: "Union News")
        XCTAssertTrue(
            revealElement(newsRow, in: scrollableContainer()),
            "Union News candidate row was not visible"
        )
        tapElement(newsRow)

        let replaceConfirm = app.buttons["totp-enroll.replace-confirm"].firstMatch
        XCTAssertTrue(
            replaceConfirm.waitForExistence(timeout: 5),
            "Replace confirmation was not presented for an entry with a code"
        )
        tapElement(replaceConfirm)

        // Cancelling the editor returns to the destination list instead of
        // destroying the incoming code.
        let editorCancel = app.buttons["entry-edit.cancel"]
        XCTAssertTrue(editorCancel.waitForExistence(timeout: 5), "Editor did not open after Replace")
        tapElement(editorCancel)

        let discardButton = app.buttons["Discard Changes"].firstMatch
        XCTAssertTrue(
            discardButton.waitForExistence(timeout: 5),
            "Discard prompt was not presented for the dirty enrollment editor"
        )
        tapElement(discardButton)

        waitForDestinationSheet()
        dismissDestinationSheet()
    }

    func testDeepLinkNewEntryPrefillsFromLink() {
        openEnrollmentLinkAndUnlock("otpauth://totp/Fresh%20Service:alice@fresh.example?secret=JBSWY3DPEHPK3PXP&issuer=Fresh%20Service")

        let newEntryButton = app.buttons["totp-enroll.new-entry"]
        XCTAssertTrue(newEntryButton.waitForExistence(timeout: 5), "New Entry button was not visible")
        tapElement(newEntryButton)

        // Let the group-picker push settle before touching its rows: a row can
        // exist mid-animation with no usable frame, and hittability checks on
        // it throw rather than return false.
        let groupPickerBar = app.navigationBars["Choose Group"]
        XCTAssertTrue(groupPickerBar.waitForExistence(timeout: 5), "Group picker did not open")

        let unionGroupOption = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'totp-enroll.group.' AND label CONTAINS[c] 'Union'")
        ).firstMatch
        XCTAssertTrue(
            revealElement(unionGroupOption, in: scrollableContainer()),
            "Union group option was not visible in the group picker"
        )
        tapElement(unionGroupOption)

        let titleField = app.textFields["entry-edit.title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5), "Entry editor did not open for the new entry")
        XCTAssertEqual(
            titleField.value as? String,
            "Fresh Service",
            "New entry title was not prefilled from the link's issuer"
        )

        saveEditorAndWaitForDismissal()
        waitForDestinationSheetGone()

        openGroup(named: "Union")
        openEntry(named: "Fresh Service")
        assertDetailRendersCode(digits: 6)
    }

    func testDeepLinkUnsupportedTypeShowsAlert() {
        openOTPAuthURL("otpauth://hotp/Legacy:bob@example.com?secret=JBSWY3DPEHPK3PXP&counter=1")

        let alert = app.alerts["Couldn’t Add Verification Code"]
        XCTAssertTrue(
            alert.waitForExistence(timeout: KeeForgeUITestCase.ciElementTimeout),
            "The unsupported-type alert did not appear for an otpauth://hotp link"
        )
        tapElement(alert.buttons["OK"])
    }

    func testDeepLinkReadOnlyDatabaseShowsExplanation() {
        openEnrollmentLinkAndUnlock("otpauth://totp/Example:alice@example.com?secret=JBSWY3DPEHPK3PXP&issuer=Example")

        let readOnlyTitle = app.staticTexts["Read-Only Database"]
        XCTAssertTrue(
            readOnlyTitle.waitForExistence(timeout: KeeForgeUITestCase.ciElementTimeout),
            "The read-only explanation did not appear for a read-only database"
        )
        dismissDestinationSheet()
    }
}
