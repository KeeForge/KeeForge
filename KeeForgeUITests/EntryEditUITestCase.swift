import XCTest

@MainActor
class EntryEditUITestCase: KeeForgeUITestCase {
    let workGroupName = "Work"
    let socialGroupName = "Social"
    let recycleBinGroupName = "Recycle Bin"

    let discordEntryTitle = "Discord"
    let twitterEntryTitle = "Twitter"

    let createdEntryTitle = "AAA UI Created Entry"
    let generatedPasswordEntryTitle = "AAB Generated Password Entry"
    let firstConflictDiscordTitle = "Discord Conflict Pass 1"
    let secondConflictDiscordTitle = "Discord Conflict Pass 2"

    override func configureLaunch(app: XCUIApplication) throws {
        if name.contains("testSaveConflictOffersMergeReloadAndConflictCopy") {
            app.launchEnvironment["UI_TEST_LOCAL_SAVE_CONFLICT_COUNT"] = "2"
        }
        if name.contains("testReadOnlyDatabase") {
            app.launchEnvironment["UI_TEST_DATABASE_READ_ONLY"] = "1"
        }
    }

    /// Scrolls the entry editor with slow drags until `element` is tappable and
    /// clear of the keyboard. On a small screen `swipeUp()` leaves the editor in
    /// place while the keyboard covers a custom-field row, so `revealElement`
    /// cannot reach it; a slow drag scrolls it as a finger would.
    func revealFormElement(_ element: XCUIElement) -> Bool {
        let keyboard = app.keyboards.firstMatch
        func isReachable() -> Bool {
            guard element.exists, element.isHittable else { return false }
            let bottom = keyboard.exists ? keyboard.frame.minY : app.windows.firstMatch.frame.maxY
            return element.frame.maxY <= bottom
        }
        // The list's side margin: a slow drag that starts on a text field does not scroll.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.45))
        for offset in Array(repeating: -220.0, count: 6) + Array(repeating: 220.0, count: 10) {
            if isReachable() { return true }
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: offset)), withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        return isReachable()
    }

    func openAddMenu(file: StaticString = #filePath, line: UInt = #line) {
        let addButton = app.buttons["entry-list.add-entry"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5), "Add menu button was not visible", file: file, line: line)

        // Right after a create/save the workspace is briefly disabled behind the
        // saving overlay, so the first tap can be swallowed. Retry until the menu
        // items actually appear.
        let newEntryItem = app.buttons["New Entry"]
        let newGroupItem = app.buttons["New Group"]
        for _ in 0..<4 {
            addButton.tap()
            if newEntryItem.waitForExistence(timeout: 2) || newGroupItem.exists {
                return
            }
        }
        XCTAssertTrue(
            newEntryItem.waitForExistence(timeout: 2) || newGroupItem.exists,
            "Add menu did not open",
            file: file,
            line: line
        )
    }

    /// Picks one option from the toolbar sort menu. Choosing an already
    /// selected option keeps it, so this sets the preference either way.
    func selectSortOption(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let sortMenu = app.buttons["sort.menu"]
        XCTAssertTrue(sortMenu.waitForExistence(timeout: 5), "Sort menu button was not visible", file: file, line: line)
        tapElement(sortMenu)

        let option = app.buttons[label]
        XCTAssertTrue(option.waitForExistence(timeout: 5), "Sort option '\(label)' was not visible", file: file, line: line)
        tapElement(option)
        XCTAssertTrue(option.waitForNonExistence(timeout: 5), "Sort menu did not close after choosing '\(label)'", file: file, line: line)
    }

    func tapAddEntry(file: StaticString = #filePath, line: UInt = #line) {
        openAddMenu(file: file, line: line)

        let newEntryButton = app.buttons["New Entry"]
        XCTAssertTrue(newEntryButton.waitForExistence(timeout: 5), "New Entry action was not visible", file: file, line: line)
        chooseAddMenuItem(newEntryButton)
    }

    /// A tap that lands while the menu is still opening leaves it open with nothing chosen.
    private func chooseAddMenuItem(_ item: XCUIElement) {
        item.tap()
        if item.waitForNonExistence(timeout: 2) == false {
            item.tap()
        }
    }

    func createGroup(
        named name: String,
        expectSuccess: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        openAddMenu(file: file, line: line)

        let newGroupButton = app.buttons["New Group"]
        XCTAssertTrue(newGroupButton.waitForExistence(timeout: 5), "New Group action was not visible", file: file, line: line)
        chooseAddMenuItem(newGroupButton)

        let nameField = app.textFields["group-create.name-field"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5), "Group name field was not visible", file: file, line: line)
        replaceText(in: nameField, with: name)

        let createButton = app.buttons["group-create.confirm"]
        XCTAssertTrue(createButton.waitForExistence(timeout: 5), "Create group button was not visible", file: file, line: line)
        createButton.tap()

        if expectSuccess {
            XCTAssertTrue(waitForElementToDisappear(createButton, timeout: 5), "Group prompt did not dismiss after creation", file: file, line: line)
        }
    }

    func createEntry(
        title: String,
        username: String?,
        password: String?,
        expectDismissAfterSave: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        tapAddEntry(file: file, line: line)

        let titleField = app.textFields["entry-edit.title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5), "Title field was not visible", file: file, line: line)
        replaceText(in: titleField, with: title)

        if let username {
            let usernameField = app.textFields["entry-edit.username-field"]
            XCTAssertTrue(usernameField.waitForExistence(timeout: 5), "Username field was not visible", file: file, line: line)
            replaceText(in: usernameField, with: username)
        }

        if let password {
            let passwordField = app.textFields["entry-edit.password-field"]
            XCTAssertTrue(passwordField.waitForExistence(timeout: 5), "Password field was not visible", file: file, line: line)
            replaceText(in: passwordField, with: password)
        }

        let saveButton = app.buttons["entry-edit.save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5), "Entry editor save button was not visible", file: file, line: line)
        saveButton.tap()
        XCTAssertTrue(
            waitForSaveCompletion(saveButton: saveButton, timeout: 10, dismissConflict: true) == expectDismissAfterSave,
            expectDismissAfterSave ? "Entry editor did not dismiss after save" : "Entry editor unexpectedly dismissed after save",
            file: file,
            line: line
        )
    }

    func editCurrentEntryTitle(to title: String, file: StaticString = #filePath, line: UInt = #line) {
        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5), "Edit button was not visible", file: file, line: line)
        editButton.tap()

        let titleField = app.textFields["entry-edit.title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5), "Title field was not visible", file: file, line: line)
        replaceText(in: titleField, with: title)

        let saveButton = app.buttons["entry-edit.save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5), "Entry editor save button was not visible", file: file, line: line)
        saveButton.tap()
        XCTAssertTrue(waitForSaveCompletion(saveButton: saveButton, timeout: 10), "Entry editor did not dismiss after save", file: file, line: line)
    }

    /// From an entry's detail screen: opens the editor, reveals the bottom
    /// "Delete Entry" button, and taps it so the delete confirmation dialog
    /// is presented.
    func openEditorDeleteDialog(file: StaticString = #filePath, line: UInt = #line) {
        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5), "Edit button was not visible", file: file, line: line)
        editButton.tap()

        let deleteButton = app.buttons["entry-edit.delete"]
        XCTAssertTrue(revealElement(deleteButton), "Editor Delete Entry button was not visible", file: file, line: line)
        tapElement(deleteButton)
    }

    func lockAndReopenVault(file: StaticString = #filePath, line: UInt = #line) {
        let lockButton = currentLockButton()
        XCTAssertTrue(lockButton.waitForExistence(timeout: 5), "Lock button was not visible", file: file, line: line)
        tapElement(lockButton)
        XCTAssertTrue(waitForLockedState(timeout: 10), "Locked state did not appear after locking", file: file, line: line)
        unlockSuccessfully(file: file, line: line)
    }

    func openGroup(named name: String, file: StaticString = #filePath, line: UInt = #line) {
        let group = firstRowMatching(name: name, preferredIdentifier: "group.navlink")
        XCTAssertTrue(revealRow(group), "Group '\(name)' was not visible", file: file, line: line)
        tapElement(group)

        // A freshly rebuilt list — e.g. immediately after `reloadDiscardingDraft`
        // resets the navigation stack — can swallow the first tap, or mis-land
        // it and push the wrong screen. Confirm we actually pushed into the
        // group (its title becomes the nav bar); otherwise pop any mis-pushed
        // screen, retry once, and fail here with a clear message rather than
        // letting a later assertion fail misleadingly.
        if app.navigationBars[name].waitForExistence(timeout: 5) {
            return
        }

        var retry = firstRowMatching(name: name, preferredIdentifier: "group.navlink")
        if retry.exists == false || retry.isHittable == false {
            tapBackButton(file: file, line: line)
            let deadline = Date().addingTimeInterval(5)
            repeat {
                retry = firstRowMatching(name: name, preferredIdentifier: "group.navlink")
                if retry.exists { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            } while Date() < deadline
        }
        XCTAssertTrue(
            revealRow(retry),
            "Group '\(name)' was not visible to retry opening it",
            file: file,
            line: line
        )
        tapElement(retry)
        XCTAssertTrue(
            app.navigationBars[name].waitForExistence(timeout: Self.ciElementTimeout),
            "Group '\(name)' did not open: its navigation bar never appeared after the retry tap",
            file: file,
            line: line
        )
    }

    /// Swipes a row open and waits for its trailing delete action, retrying the
    /// swipe because a single `swipeLeft()` occasionally fails to reveal the
    /// action under load.
    @discardableResult
    func revealSwipeDeleteButton(
        on row: XCUIElement,
        identifier: String,
        attempts: Int = 4,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let deleteButton = app.buttons[identifier]
        for _ in 0..<attempts {
            row.swipeLeft()
            if deleteButton.waitForExistence(timeout: 2) {
                return deleteButton
            }
        }
        XCTAssertTrue(
            deleteButton.waitForExistence(timeout: 2),
            "Swipe delete action '\(identifier)' was not visible",
            file: file,
            line: line
        )
        return deleteButton
    }

    /// Opens a row context menu and waits for one of its actions, retrying the
    /// long press because XCTest can report a row as hittable just before the
    /// gesture is swallowed by list settling or the saving overlay.
    @discardableResult
    func revealContextMenuButton(
        rowNamed name: String,
        identifier: String,
        preferredIdentifier: String,
        attempts: Int = 4,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let action = app.buttons[identifier]
        for _ in 0..<attempts {
            let row = firstRowMatching(name: name, preferredIdentifier: preferredIdentifier)
            if revealElement(row) {
                row.press(forDuration: 1.2)
                if action.waitForExistence(timeout: 2) {
                    return action
                }
            }
        }
        XCTAssertTrue(
            action.waitForExistence(timeout: 2),
            "Context action '\(identifier)' was not visible for row '\(name)'",
            file: file,
            line: line
        )
        return action
    }

    func openEntry(named name: String, file: StaticString = #filePath, line: UInt = #line) {
        let entry = firstRowMatching(name: name, preferredIdentifier: "entry.navlink")
        XCTAssertTrue(revealRow(entry), "Entry '\(name)' was not visible", file: file, line: line)
        tapElement(entry)
    }

    func openEntry(named entryName: String, inGroup groupName: String, file: StaticString = #filePath, line: UInt = #line) {
        if app.navigationBars[groupName].exists == false {
            openGroup(named: groupName, file: file, line: line)
        }
        openEntry(named: entryName, file: file, line: line)
    }

    func entry(named name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'entry.navlink' AND label CONTAINS[c] %@", name)
        ).firstMatch
    }

    /// The picker's rows carry a UUID-keyed identifier, so they are matched by
    /// that prefix plus the group's name rather than by identifier alone.
    func moveDestination(named name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier BEGINSWITH 'move-picker.group.' AND label CONTAINS[c] %@",
                name
            )
        ).firstMatch
    }

    func group(named name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'group.navlink' AND label CONTAINS[c] %@", name)
        ).firstMatch
    }

    func readOnlyIndicator() -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "database.read-only-indicator").firstMatch
    }

    func waitForUnsavedIndicator(
        isPresent: Bool,
        timeout: TimeInterval = 5
    ) -> Bool {
        let indicator = app.descendants(matching: .any).matching(identifier: "database.unsaved-indicator").firstMatch
        let deadline = Date().addingTimeInterval(timeout)

        repeat {
            if indicator.exists == isPresent {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline

        return indicator.exists == isPresent
    }

    /// Wait for the save to complete. Returns true if the save button disappears
    /// (normal save) or a conflict alert appears (conflict save).
    func waitForSaveCompletion(
        saveButton: XCUIElement,
        timeout: TimeInterval = 10,
        dismissConflict: Bool = false
    ) -> Bool {
        let conflictCancelButton = app.buttons["save-conflict.cancel"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)

        repeat {
            if saveButton.exists == false { return true }
            if conflictCancelButton.exists {
                if dismissConflict {
                    conflictCancelButton.tap()
                    return waitForElementToDisappear(saveButton, timeout: 5)
                }
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline

        // One query can outlast the timeout on a busy machine, so the alert may have appeared since the last look.
        return saveButton.exists == false || (dismissConflict == false && conflictCancelButton.exists)
    }

    func waitForSaveConflictAlert(timeout: TimeInterval = 10) -> Bool {
        app.alerts["Save Conflict"].waitForExistence(timeout: timeout)
    }

    func waitForElementToDisappear(
        _ element: XCUIElement,
        timeout: TimeInterval = 5
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)

        repeat {
            if element.exists == false {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline

        return element.exists == false
    }

    func waitForAutosaveAttempt(
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let savingOverlay = app.descendants(matching: .any)
            .matching(identifier: "database.saving-overlay").firstMatch
        // Fast saves and cancelled edits may never expose the overlay to XCTest.
        _ = savingOverlay.waitForExistence(timeout: 1)
        XCTAssertTrue(
            savingOverlay.waitForNonExistence(timeout: timeout),
            "Database save did not finish before the next interaction",
            file: file,
            line: line
        )
    }

    func firstRowMatching(name: String, preferredIdentifier: String) -> XCUIElement {
        let predicate = NSPredicate(format: "label CONTAINS[c] %@", name)
        let preferredQuery = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS[c] %@", preferredIdentifier, name)
        )
        let buttonQuery = app.buttons.matching(predicate)
        let cellQuery = app.cells.matching(predicate)

        let candidates = preferredQuery.allElementsBoundByIndex + buttonQuery.allElementsBoundByIndex + cellQuery.allElementsBoundByIndex
        return candidates.first(where: { $0.exists && $0.isHittable })
            ?? candidates.first(where: { $0.exists })
            ?? preferredQuery.firstMatch
    }
}
