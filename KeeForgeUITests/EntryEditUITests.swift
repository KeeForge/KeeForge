import XCTest

@MainActor
final class EntryCreateSmokeUITests: EntryEditUITestCase {
    func testCreateEntryInWorkGroupSavesAndOpensItsDetail() {
        unlockSuccessfully()

        openGroup(named: workGroupName)
        createEntry(
            title: createdEntryTitle,
            username: "ui-created-user",
            password: nil
        )

        XCTAssertTrue(app.staticTexts["entry-detail.title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["entry-detail.title"].label, createdEntryTitle)
        XCTAssertTrue(app.staticTexts["ui-created-user"].waitForExistence(timeout: 5))
        if usesRegularWidthLayout == false {
            tapBackButton()
        } else {
            revealSidebarIfNeeded()
        }
        XCTAssertTrue(
            revealElement(entry(named: createdEntryTitle)),
            "Created entry was not visible in the Work group after saving"
        )
        openEntry(named: createdEntryTitle)
        XCTAssertTrue(app.staticTexts["ui-created-user"].waitForExistence(timeout: 5))
    }

    func testCreateGroupInWorkGroupSavesAndShowsInList() {
        unlockSuccessfully()

        openGroup(named: workGroupName)
        createGroup(named: "UI Created Group")
        waitForAutosaveAttempt()

        XCTAssertTrue(
            revealElement(firstRowMatching(name: "UI Created Group", preferredIdentifier: "group.navlink")),
            "Created group was not visible in the Work group after saving"
        )
    }
}

@MainActor
final class EntryEditSmokeUITests: EntryEditUITestCase {
    func testEditedTitleAndUsernameRefreshGroupSearchAndTitleSorting() {
        let updatedTitle = "AAA Discord UI Edited"
        let updatedUsername = "ui-edited-user"

        unlockSuccessfully()

        // Sort preferences persist in the app's defaults, which other tests change.
        selectSortOption("Title")
        selectSortOption("Ascending")
        openGroup(named: socialGroupName)
        let discordRow = entry(named: discordEntryTitle)
        let twitterRow = entry(named: twitterEntryTitle)
        XCTAssertTrue(revealElement(discordRow), "Discord row was not visible")
        XCTAssertTrue(revealElement(twitterRow), "Twitter row was not visible")
        XCTAssertLessThan(discordRow.frame.minY, twitterRow.frame.minY, "Title ascending sort was not in effect before the edit")

        openEntry(named: discordEntryTitle, inGroup: socialGroupName)
        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5), "Edit button was not visible")
        tapElement(editButton)

        replaceText(in: app.textFields["entry-edit.title-field"], with: updatedTitle)
        replaceText(in: app.textFields["entry-edit.username-field"], with: updatedUsername)

        let saveButton = app.buttons["entry-edit.save"]
        tapElement(saveButton)
        XCTAssertTrue(waitForSaveCompletion(saveButton: saveButton, timeout: 10))

        XCTAssertTrue(app.navigationBars[updatedTitle].waitForExistence(timeout: 5))
        tapBackButton()

        let updatedRow = entry(named: updatedTitle)
        XCTAssertTrue(revealElement(updatedRow), "Edited entry title did not refresh in the Social group")
        XCTAssertTrue(updatedRow.label.contains(updatedUsername), "Edited username did not refresh in the Social group")

        XCTAssertTrue(revealElement(twitterRow), "Twitter comparison row was not visible")
        XCTAssertLessThan(updatedRow.frame.minY, twitterRow.frame.minY, "Title sorting did not refresh after the edit")

        tapBackButton()
        let searchField = activateSearchField()
        clearSearchField(searchField)
        searchField.typeText(updatedUsername)

        let searchRow = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'search.entry.navlink' AND label CONTAINS[c] %@", updatedTitle)
        ).firstMatch
        XCTAssertTrue(searchRow.waitForExistence(timeout: 5), "Edited username did not refresh the search index")
        XCTAssertTrue(searchRow.label.contains(updatedUsername))
    }

    func testRevealedPasswordUpdatesAndWrapsWithoutExtraCharacters() {
        let updatedPassword = String(repeating: "Ab3!", count: 24)

        unlockSuccessfully()
        openEntry(named: discordEntryTitle, inGroup: socialGroupName)

        let revealButton = app.buttons["entry.password.reveal"]
        XCTAssertTrue(revealButton.waitForExistence(timeout: Self.ciElementTimeout))
        revealButton.tap()
        XCTAssertTrue(app.staticTexts["discordpass!@#"].waitForExistence(timeout: Self.ciElementTimeout))

        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5))
        editButton.tap()

        let concealedPasswordField = app.secureTextFields["entry-edit.password-field"]
        XCTAssertTrue(concealedPasswordField.waitForExistence(timeout: 5))
        app.buttons["entry-edit.password-visibility-button"].tap()

        let passwordField = app.textFields["entry-edit.password-field"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 5))
        replaceText(in: passwordField, with: updatedPassword)

        let saveButton = app.buttons["entry-edit.save"]
        saveButton.tap()
        XCTAssertTrue(waitForSaveCompletion(saveButton: saveButton, timeout: 10))

        let revealedPassword = app.staticTexts[updatedPassword]
        XCTAssertTrue(
            revealedPassword.waitForExistence(timeout: Self.ciElementTimeout),
            "The already-revealed password did not refresh after the edit was saved"
        )
        XCTAssertEqual(revealedPassword.label, updatedPassword)
        XCTAssertGreaterThan(revealedPassword.frame.height, 30, "The long password should wrap onto multiple lines")

        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "wrapped-revealed-password"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCustomFieldProtectionCanBeSavedRevealedAndRemoved() {
        unlockSuccessfully()
        openEntry(named: discordEntryTitle, inGroup: socialGroupName)
        let edit = app.buttons["entry-detail.edit"]
        tapElement(edit)
        let addField = app.buttons["entry-edit.custom-field.add"]
        XCTAssertTrue(revealElement(addField))
        tapElement(addField)
        let name = app.textFields["entry-edit.custom-field.name-field.0"]
        XCTAssertTrue(revealFormElement(name))
        replaceText(in: name, with: "PIN")
        let value = app.descendants(matching: .any)["entry-edit.custom-field.value-field.0"].firstMatch
        XCTAssertTrue(revealFormElement(value))
        replaceText(in: value, with: "1234")
        toggleCustomFieldProtection(at: 0)
        XCTAssertTrue(app.secureTextFields["entry-edit.custom-field.value-field.0"].waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "custom-field-protection"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let save = app.buttons["entry-edit.save"]
        tapElement(save)
        XCTAssertTrue(waitForSaveCompletion(saveButton: save, timeout: 10))
        let reveal = app.buttons["entry.protected-field.pin.reveal"]
        XCTAssertTrue(revealElement(reveal))
        XCTAssertFalse(app.staticTexts["1234"].exists)
        tapElement(reveal)
        XCTAssertTrue(app.staticTexts["1234"].waitForExistence(timeout: 5))
        XCTAssertTrue(revealElement(edit))
        tapElement(edit)
        XCTAssertTrue(revealFormElement(app.secureTextFields["entry-edit.custom-field.value-field.0"]))
        toggleCustomFieldProtection(at: 0)
        XCTAssertTrue(app.secureTextFields["entry-edit.custom-field.value-field.0"].waitForNonExistence(timeout: 5))
        tapElement(save)
        XCTAssertTrue(waitForSaveCompletion(saveButton: save, timeout: 10))
        XCTAssertTrue(revealElement(app.buttons["entry.copy.pin"]))
        XCTAssertFalse(reveal.exists)
    }

    func testAddedCustomFieldIsSavedAndShownOnTheEntry() {
        unlockSuccessfully()
        openEntry(named: discordEntryTitle, inGroup: socialGroupName)

        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5))
        tapElement(editButton)

        let addFieldButton = app.buttons["entry-edit.custom-field.add"]
        XCTAssertTrue(revealElement(addFieldButton), "Add Field was not reachable")
        tapElement(addFieldButton)

        let saveButton = app.buttons["entry-edit.save"]
        // A multi-line TextField surfaces as a text view, not a text field.
        let valueField = app.descendants(matching: .any)["entry-edit.custom-field.value-field.0"].firstMatch
        XCTAssertTrue(revealFormElement(valueField), "The new field's value field was not reachable")
        replaceText(in: valueField, with: "42")
        XCTAssertTrue(
            app.staticTexts["entry-edit.custom-field.error.0"].waitForExistence(timeout: 5),
            "A value without a name should explain why it cannot be saved"
        )
        XCTAssertFalse(saveButton.isEnabled)

        let firstName = app.textFields["entry-edit.custom-field.name-field.0"]
        XCTAssertTrue(revealFormElement(firstName))
        replaceText(in: firstName, with: "Account Number")
        XCTAssertTrue(app.staticTexts["entry-edit.custom-field.error.0"].waitForNonExistence(timeout: 5))

        XCTAssertTrue(revealFormElement(addFieldButton))
        tapElement(addFieldButton)
        let secondName = app.textFields["entry-edit.custom-field.name-field.1"]
        XCTAssertTrue(revealFormElement(secondName))
        replaceText(in: secondName, with: "Zulu")

        let reorder = app.buttons["entry-edit.custom-field.reorder"]
        XCTAssertTrue(revealFormElement(reorder))
        tapElement(reorder)
        let firstRow = app.descendants(matching: .any)["entry-edit.custom-field.order.0"].firstMatch
        XCTAssertTrue(firstRow.waitForExistence(timeout: 5))
        let handles = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Reorder'"))
        XCTAssertTrue(handles.element(boundBy: 1).waitForExistence(timeout: 5), "Reorder handles did not appear")
        handles.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
            forDuration: 1,
            thenDragTo: handles.element(boundBy: 1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.0)),
            withVelocity: .slow,
            thenHoldForDuration: 1
        )
        let reordered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Zulu'"), object: firstRow)
        XCTAssertEqual(
            XCTWaiter().wait(for: [reordered], timeout: 5),
            .completed,
            "Dragging the first field below the second did not reorder them"
        )
        let orderAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        orderAttachment.name = "custom-field-reorder-list"
        orderAttachment.lifetime = .keepAlways
        add(orderAttachment)
        tapElement(app.buttons["entry-edit.custom-field.order.done"])
        XCTAssertTrue(revealFormElement(firstName))
        XCTAssertEqual(firstName.value as? String, "Zulu")

        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "custom-field-editor"
        attachment.lifetime = .keepAlways
        add(attachment)

        tapElement(saveButton)
        XCTAssertTrue(waitForSaveCompletion(saveButton: saveButton, timeout: 10))

        let copyButton = app.buttons["entry.copy.account_number"]
        XCTAssertTrue(revealElement(copyButton), "The saved custom field was not shown on the entry")
        XCTAssertTrue(revealElement(editButton))
        tapElement(editButton)
        XCTAssertTrue(revealFormElement(app.textFields["entry-edit.custom-field.name-field.0"]))
        XCTAssertEqual(app.textFields["entry-edit.custom-field.name-field.0"].value as? String, "Zulu")
        XCTAssertTrue(revealFormElement(app.textFields["entry-edit.custom-field.name-field.1"]))
        XCTAssertEqual(app.textFields["entry-edit.custom-field.name-field.1"].value as? String, "Account Number")
    }

    func testAddedURLIsSavedAndShownOnTheEntry() {
        unlockSuccessfully()
        openEntry(named: discordEntryTitle, inGroup: socialGroupName)

        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5))
        tapElement(editButton)

        let addURLButton = app.buttons["entry-edit.additional-url.add"]
        XCTAssertTrue(revealElement(addURLButton), "Add Another URL was not reachable")
        tapElement(addURLButton)

        let saveButton = app.buttons["entry-edit.save"]
        XCTAssertFalse(saveButton.isEnabled, "An empty URL row is not a change")

        let urlField = app.textFields["entry-edit.additional-url.field.0"]
        XCTAssertTrue(revealElement(urlField), "The new URL field was not reachable")
        replaceText(in: urlField, with: "https://second.example")

        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "additional-url-editor"
        attachment.lifetime = .keepAlways
        add(attachment)

        tapElement(saveButton)
        XCTAssertTrue(waitForSaveCompletion(saveButton: saveButton, timeout: 10))

        XCTAssertTrue(
            revealElement(app.staticTexts["https://second.example"]),
            "The saved URL was not shown on the entry"
        )
        XCTAssertFalse(
            revealElement(app.buttons["entry.copy.kp2a_url_1"]),
            "The saved URL was listed a second time under Custom Fields"
        )
    }

    func testExpiryIsSetFromAPresetShownOnTheEntryAndTurnedOff() {
        unlockSuccessfully()
        openEntry(named: discordEntryTitle, inGroup: socialGroupName)
        let expiryRow = app.descendants(matching: .any)["entry-detail.expiry"].firstMatch
        XCTAssertFalse(expiryRow.exists, "Precondition: the fixture entry does not expire")

        let editButton = app.buttons["entry-detail.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5))
        tapElement(editButton)

        XCTAssertTrue(app.textFields["entry-edit.title-field"].waitForExistence(timeout: Self.ciElementTimeout))
        XCTAssertTrue(editButton.waitForNonExistence(timeout: Self.ciElementTimeout))

        let expiryToggle = app.switches["entry-edit.expiry.toggle"]
        XCTAssertTrue(revealElement(expiryToggle), "The Expires switch was not reachable")
        setSwitch(expiryToggle, isOn: true)

        let presets = app.buttons["entry-edit.expiry.presets"]
        XCTAssertTrue(revealElement(presets), "The expiry presets were not reachable")
        // XCTest chooses a hit point above the nested menu button on iOS 18.
        presets.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let oneYear = menuButton(identifier: "entry-edit.expiry.preset.12", label: "In 1 Year")
        XCTAssertTrue(oneYear.waitForExistence(timeout: 5), "The one-year preset was not offered")
        tapElement(oneYear)
        XCTAssertTrue(app.descendants(matching: .any)["entry-edit.expiry.date-picker"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["entry-edit.expiry.past-warning"].firstMatch.exists)

        let editorAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        editorAttachment.name = "expiry-editor"
        editorAttachment.lifetime = .keepAlways
        add(editorAttachment)

        let saveButton = app.buttons["entry-edit.save"]
        tapElement(saveButton)
        XCTAssertTrue(waitForSaveCompletion(saveButton: saveButton, timeout: 10))

        XCTAssertTrue(revealElement(expiryRow), "The saved expiry was not shown on the entry")
        XCTAssertFalse(app.descendants(matching: .any)["entry-detail.expired-warning"].firstMatch.exists)

        let detailAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        detailAttachment.name = "expiry-detail"
        detailAttachment.lifetime = .keepAlways
        add(detailAttachment)

        XCTAssertTrue(revealElement(editButton, direction: .down), "Edit button was not reachable")
        tapElement(editButton)
        XCTAssertTrue(app.textFields["entry-edit.title-field"].waitForExistence(timeout: Self.ciElementTimeout))
        XCTAssertTrue(editButton.waitForNonExistence(timeout: Self.ciElementTimeout))
        XCTAssertTrue(revealElement(expiryToggle), "The Expires switch was not reachable")
        XCTAssertEqual(expiryToggle.value as? String, "1", "The editor did not open on the saved expiry")
        setSwitch(expiryToggle, isOn: false)
        tapElement(saveButton)
        XCTAssertTrue(waitForSaveCompletion(saveButton: saveButton, timeout: 10))

        XCTAssertTrue(expiryRow.waitForNonExistence(timeout: 5), "Turning Expires off did not remove the expiry")
    }
}

@MainActor
final class EntryDeleteSmokeUITests: EntryEditUITestCase {
    func testRestoreEntryReturnsToOriginalGroup() {
        unlockSuccessfully()
        openGroup(named: socialGroupName)
        revealContextMenuButton(rowNamed: discordEntryTitle, identifier: "entry-row.delete-context", preferredIdentifier: "entry.navlink").tap()
        let alertDeleteButton = app.alerts.buttons["Delete"]
        XCTAssertTrue(alertDeleteButton.waitForExistence(timeout: 5))
        alertDeleteButton.tap()
        waitForAutosaveAttempt()
        XCTAssertFalse(entry(named: discordEntryTitle).exists)
        tapBackButton()
        selectDatabaseView(.recycleBin)
        XCTAssertTrue(revealElement(entry(named: discordEntryTitle)))
        let origin = app.staticTexts.matching(
            NSPredicate(format: "identifier == 'recycle-bin.origin' AND label CONTAINS[c] %@", socialGroupName)
        ).firstMatch
        XCTAssertTrue(origin.waitForExistence(timeout: 5), "A recycled entry should say where it came from")
        revealContextMenuButton(rowNamed: discordEntryTitle, identifier: "entry-row.restore-context", preferredIdentifier: "entry.navlink").tap()
        waitForAutosaveAttempt()
        XCTAssertFalse(entry(named: discordEntryTitle).exists)
        selectDatabaseView(.groups)
        openGroup(named: socialGroupName)
        XCTAssertTrue(revealElement(entry(named: discordEntryTitle)))
    }

    func testRestoreToGroupPutsTheEntryWhereTheUserChooses() {
        unlockSuccessfully()
        openGroup(named: socialGroupName)
        revealContextMenuButton(rowNamed: discordEntryTitle, identifier: "entry-row.delete-context", preferredIdentifier: "entry.navlink").tap()
        app.alerts.buttons["Delete"].tap()
        waitForAutosaveAttempt()
        tapBackButton()
        selectDatabaseView(.recycleBin)
        revealContextMenuButton(rowNamed: discordEntryTitle, identifier: "entry-row.restore-to-group-context", preferredIdentifier: "entry.navlink").tap()
        let destination = moveDestination(named: workGroupName)
        XCTAssertTrue(destination.waitForExistence(timeout: 5), "Restore to Group… did not offer '\(workGroupName)'")
        destination.tap()
        waitForAutosaveAttempt()
        XCTAssertFalse(entry(named: discordEntryTitle).exists)
        selectDatabaseView(.groups)
        openGroup(named: workGroupName)
        XCTAssertTrue(revealElement(entry(named: discordEntryTitle)), "The entry should be restored into '\(workGroupName)'")
    }

    func testRestoreGroupReturnsItsSubtreeToOriginalParent() {
        unlockSuccessfully()
        revealContextMenuButton(rowNamed: workGroupName, identifier: "group-row.delete-context", preferredIdentifier: "group.navlink").tap()
        let alert = app.alerts["Delete Group?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].tap()
        waitForAutosaveAttempt()
        XCTAssertFalse(group(named: workGroupName).exists)
        selectDatabaseView(.recycleBin)
        openGroup(named: workGroupName)
        revealContextMenuButton(rowNamed: "Internal", identifier: "group-row.restore-context", preferredIdentifier: "group.navlink").tap()
        let cancel = app.buttons["move-picker.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(revealElement(group(named: "Internal")))
        revealContextMenuButton(rowNamed: "Internal", identifier: "group-row.restore-context", preferredIdentifier: "group.navlink").tap()
        let destination = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'move-picker.group.'")).firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        destination.tap()
        waitForAutosaveAttempt()
        XCTAssertFalse(group(named: "Internal").exists)
        tapBackButton()
        revealContextMenuButton(rowNamed: workGroupName, identifier: "group-row.restore-context", preferredIdentifier: "group.navlink").tap()
        waitForAutosaveAttempt()
        XCTAssertFalse(group(named: workGroupName).exists)
        selectDatabaseView(.groups)
        XCTAssertTrue(revealElement(group(named: "Internal")))
        openGroup(named: workGroupName)
        XCTAssertTrue(revealElement(entry(named: "Email")))
    }

    func testDeleteWorkGroupSoftDeleteMovesToRecycleBin() {
        unlockSuccessfully()

        let workGroup = group(named: workGroupName)
        XCTAssertTrue(revealElement(workGroup), "Work group was not visible")
        workGroup.swipeLeft()

        let deleteButton = app.buttons["group-row.delete-swipe"]
        XCTAssertTrue(deleteButton.waitForExistence(timeout: 5))
        deleteButton.tap()

        let alert = app.alerts["Delete Group?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let confirmationText = alert.staticTexts.matching(
            NSPredicate(
                format: "label CONTAINS[c] %@ AND label CONTAINS[c] %@ AND label CONTAINS[c] %@",
                workGroupName,
                "3 entries",
                "1 nested group"
            )
        ).firstMatch
        XCTAssertTrue(
            confirmationText.waitForExistence(timeout: 2),
            "Group delete confirmation did not include the group name and subtree counts"
        )
        alert.buttons["Delete"].tap()
        waitForAutosaveAttempt()

        XCTAssertFalse(group(named: workGroupName).exists)

        selectDatabaseView(.recycleBin)
        XCTAssertTrue(
            revealElement(group(named: workGroupName)),
            "Work group was not moved into the recycle bin"
        )
    }

    func testDeleteGroupInsideRecycleBinDeletesPermanently() {
        unlockSuccessfully()

        createRecycleBinByDeletingEmptyGroup()

        // The bin is a view of its own, so the group list has no bin row that
        // could offer to delete, edit, or move it.
        XCTAssertTrue(revealElement(group(named: workGroupName)), "Root group list was not visible")
        XCTAssertFalse(group(named: recycleBinGroupName).exists, "The recycle bin was listed as a group")

        selectDatabaseView(.recycleBin)
        let recycledEmptyGroup = group(named: "Empty")
        XCTAssertTrue(revealElement(recycledEmptyGroup), "Recycled Empty group was not visible")

        let deleteButton = revealSwipeDeleteButton(on: recycledEmptyGroup, identifier: "group-row.delete-swipe")
        deleteButton.tap()

        let alert = app.alerts["Delete Permanently?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete Permanently"].tap()
        waitForAutosaveAttempt()

        XCTAssertFalse(group(named: "Empty").exists)
    }

    func testEditorDeletePermanentlyDismissesEditorAndReturnsToGroupList() {
        unlockSuccessfully()

        openEntry(named: twitterEntryTitle, inGroup: socialGroupName)
        openEditorDeleteDialog()

        let deletePermanentlyButton = app.buttons["Delete Permanently"]
        XCTAssertTrue(deletePermanentlyButton.waitForExistence(timeout: 5), "Delete confirmation dialog was not visible")
        deletePermanentlyButton.tap()

        // v1.10.4 wedge regression: the editor must pop on its own after a
        // permanent delete instead of staying stuck with Cancel and Save inert.
        XCTAssertTrue(
            waitForElementToDisappear(app.buttons["entry-edit.save"], timeout: 15),
            "Entry editor did not dismiss after Delete Permanently"
        )
        XCTAssertTrue(
            app.navigationBars[socialGroupName].waitForExistence(timeout: 10),
            "Did not return to the Social group list after the permanent delete"
        )
        XCTAssertFalse(entry(named: twitterEntryTitle).exists, "Permanently deleted entry was still listed in Social")

        // The screen must stay fully usable: navigate back out and confirm the
        // delete bypassed the recycle bin (nothing was moved into it).
        tapBackButton()
        XCTAssertTrue(
            revealElement(group(named: socialGroupName)),
            "Root group list was not usable after the permanent delete"
        )
        selectDatabaseView(.recycleBin)
        XCTAssertTrue(
            app.staticTexts["Recycle Bin Is Empty"].waitForExistence(timeout: 5),
            "Permanent delete unexpectedly moved the entry into the recycle bin"
        )
    }

    func testEditorDeleteMoveToRecycleBinDismissesEditorAndMovesEntry() {
        unlockSuccessfully()

        openEntry(named: discordEntryTitle, inGroup: socialGroupName)
        openEditorDeleteDialog()

        let recycleButton = app.buttons["Move to Recycle Bin"]
        XCTAssertTrue(recycleButton.waitForExistence(timeout: 5), "Delete confirmation dialog was not visible")
        recycleButton.tap()

        XCTAssertTrue(
            waitForElementToDisappear(app.buttons["entry-edit.save"], timeout: 15),
            "Entry editor did not dismiss after Move to Recycle Bin"
        )
        XCTAssertTrue(
            app.navigationBars[socialGroupName].waitForExistence(timeout: 10),
            "Did not return to the Social group list after recycling the entry"
        )
        XCTAssertFalse(entry(named: discordEntryTitle).exists, "Recycled entry was still listed in Social")

        tapBackButton()
        selectDatabaseView(.recycleBin)
        XCTAssertTrue(
            revealElement(entry(named: discordEntryTitle)),
            "Discord entry was not moved into the recycle bin"
        )
    }

    func testEditorDeleteRecycledEntryOffersOnlyPermanentDeleteAndDismisses() {
        unlockSuccessfully()

        // Recycle Twitter first so the editor is opened on an entry already in
        // the bin — its dialog offers Delete Permanently only, and the delete
        // must unwind the editor exactly like the non-recycled flow.
        openGroup(named: socialGroupName)
        let twitterEntry = entry(named: twitterEntryTitle)
        XCTAssertTrue(revealElement(twitterEntry), "Twitter entry was not visible in Social")
        twitterEntry.swipeLeft()
        let rowDeleteButton = app.buttons["entry-row.delete-swipe"]
        XCTAssertTrue(rowDeleteButton.waitForExistence(timeout: 5))
        rowDeleteButton.tap()
        app.alerts.buttons["Delete"].tap()
        waitForAutosaveAttempt()
        XCTAssertFalse(entry(named: twitterEntryTitle).exists)

        tapBackButton()
        selectDatabaseView(.recycleBin)
        openEntry(named: twitterEntryTitle)
        openEditorDeleteDialog()

        let deletePermanentlyButton = app.buttons["Delete Permanently"]
        XCTAssertTrue(deletePermanentlyButton.waitForExistence(timeout: 5), "Delete confirmation dialog was not visible")
        XCTAssertFalse(
            app.buttons["Move to Recycle Bin"].exists,
            "Recycle option was offered for an already-recycled entry"
        )
        deletePermanentlyButton.tap()

        XCTAssertTrue(
            waitForElementToDisappear(app.buttons["entry-edit.save"], timeout: 15),
            "Entry editor did not dismiss after permanently deleting a recycled entry"
        )
        XCTAssertTrue(
            waitForDatabaseView(.recycleBin, timeout: 10),
            "Did not return to the Recycle Bin list after the permanent delete"
        )
        XCTAssertFalse(
            entry(named: twitterEntryTitle).exists,
            "Permanently deleted entry was still listed in the recycle bin"
        )
    }

    private func createRecycleBinByDeletingEmptyGroup(file: StaticString = #filePath, line: UInt = #line) {
        let emptyGroup = group(named: "Empty")
        XCTAssertTrue(revealElement(emptyGroup), "Empty group was not visible", file: file, line: line)

        let deleteButton = revealSwipeDeleteButton(
            on: emptyGroup,
            identifier: "group-row.delete-swipe",
            file: file,
            line: line
        )
        deleteButton.tap()

        let alert = app.alerts["Delete Group?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Delete group alert was not visible", file: file, line: line)
        alert.buttons["Delete"].tap()
        waitForAutosaveAttempt()
    }
}

/// Deleting from the search results, which render inline inside the group list
/// rather than on a screen of their own (#118). The confirmation used to be
/// dropped there: the list hosted a second `.alert(item:)` on a presentation
/// context whose container already had one, so the context-menu item did
/// nothing and the swipe action made the row disappear without deleting it.
@MainActor
final class SearchResultsDeleteUITests: EntryEditUITestCase {
    func testContextMenuDeleteFromSearchResultsMovesEntryToRecycleBin() {
        unlockSuccessfully()
        searchForEntries(matching: twitterEntryTitle)

        let deleteButton = revealContextMenuButton(
            rowNamed: twitterEntryTitle,
            identifier: "entry-row.delete-context",
            preferredIdentifier: "search.entry.navlink"
        )
        deleteButton.tap()

        let alert = app.alerts["Delete Entry?"]
        XCTAssertTrue(
            alert.waitForExistence(timeout: Self.ciElementTimeout),
            "Delete confirmation did not present from the search results"
        )
        alert.buttons["Delete"].tap()
        waitForAutosaveAttempt()

        dismissSearch()
        selectDatabaseView(.recycleBin)
        XCTAssertTrue(
            revealElement(entry(named: twitterEntryTitle)),
            "Entry deleted from the search results was not moved into the recycle bin"
        )
    }

    func testSwipeDeleteFromSearchResultsConfirmsBeforeDeleting() {
        unlockSuccessfully()
        searchForEntries(matching: discordEntryTitle)

        let row = firstRowMatching(name: discordEntryTitle, preferredIdentifier: "search.entry.navlink")
        XCTAssertTrue(revealElement(row), "Discord was not visible in the search results")
        let deleteButton = revealSwipeDeleteButton(on: row, identifier: "entry-row.delete-swipe")
        deleteButton.tap()

        // The regression: the row animated away while the draft kept the entry,
        // so the user was shown a delete that never happened.
        let alert = app.alerts["Delete Entry?"]
        XCTAssertTrue(
            alert.waitForExistence(timeout: Self.ciElementTimeout),
            "Swipe delete in the search results did not confirm before deleting"
        )
        alert.buttons["Delete"].tap()
        waitForAutosaveAttempt()

        dismissSearch()
        selectDatabaseView(.recycleBin)
        XCTAssertTrue(
            revealElement(entry(named: discordEntryTitle)),
            "Entry swipe-deleted from the search results was not moved into the recycle bin"
        )
    }

    func testCancellingDeleteFromSearchResultsKeepsEntry() {
        unlockSuccessfully()
        searchForEntries(matching: twitterEntryTitle)

        let deleteButton = revealContextMenuButton(
            rowNamed: twitterEntryTitle,
            identifier: "entry-row.delete-context",
            preferredIdentifier: "search.entry.navlink"
        )
        deleteButton.tap()

        let alert = app.alerts["Delete Entry?"]
        XCTAssertTrue(alert.waitForExistence(timeout: Self.ciElementTimeout), "Delete confirmation did not present")
        alert.buttons["Cancel"].tap()
        waitForAutosaveAttempt()

        XCTAssertTrue(
            firstRowMatching(name: twitterEntryTitle, preferredIdentifier: "search.entry.navlink").exists,
            "Cancelling the confirmation removed the entry from the search results"
        )

        dismissSearch()
        openGroup(named: socialGroupName)
        XCTAssertTrue(
            revealElement(entry(named: twitterEntryTitle)),
            "Cancelling the confirmation deleted the entry anyway"
        )
    }

    /// Deleting the only match flips the results to their empty branch, which
    /// tears the list down in the same update that presents the confirmation.
    func testDeletingTheOnlySearchResultLeavesTheNoResultsState() {
        unlockSuccessfully()
        searchForEntries(matching: discordEntryTitle)
        XCTAssertEqual(app.staticTexts["search.results.count"].label, "results:1", "Expected exactly one match")

        let deleteButton = revealContextMenuButton(
            rowNamed: discordEntryTitle,
            identifier: "entry-row.delete-context",
            preferredIdentifier: "search.entry.navlink"
        )
        deleteButton.tap()

        let alert = app.alerts["Delete Entry?"]
        XCTAssertTrue(alert.waitForExistence(timeout: Self.ciElementTimeout), "Delete confirmation did not present")
        alert.buttons["Delete"].tap()
        waitForAutosaveAttempt()

        XCTAssertTrue(
            app.staticTexts["search.no-results"].waitForExistence(timeout: Self.ciElementTimeout),
            "Deleting the only match did not land on the no-results state"
        )
    }
}

/// Moving an entry out of the search results (#124). Move to Group was wired
/// into `GroupListView`'s own row builder only, so it was missing from the
/// shared `EntryListView` behind search and the tag browser until the macOS
/// parity pass added it there. Each shell still builds the item itself, so
/// this is what holds the search-results shell to it. The picker's own cancel
/// path is deliberately not covered here: it is `dismiss()` and nothing else,
/// shared by every surface that raises the picker, so a per-shell test would
/// buy a launch and an unlock for no failure mode of its own.
@MainActor
final class SearchResultsMoveUITests: EntryEditUITestCase {
    func testContextMenuMoveFromSearchResultsMovesEntryToChosenGroup() {
        unlockSuccessfully()
        searchForEntries(matching: twitterEntryTitle)

        let moveButton = revealContextMenuButton(
            rowNamed: twitterEntryTitle,
            identifier: "entry-row.move-context",
            preferredIdentifier: "search.entry.navlink"
        )
        moveButton.tap()

        let destination = moveDestination(named: workGroupName)
        XCTAssertTrue(
            destination.waitForExistence(timeout: Self.ciElementTimeout),
            "Move destination picker did not present from the search results"
        )
        destination.tap()
        waitForAutosaveAttempt()

        dismissSearch()
        openGroup(named: workGroupName)
        XCTAssertTrue(
            revealElement(entry(named: twitterEntryTitle)),
            "Entry moved from the search results did not land in the chosen group"
        )

        tapBackButton()
        openGroup(named: socialGroupName)
        // Anchored on a sibling that stays put, so an old group that simply
        // has not rendered yet cannot read as a successful move.
        XCTAssertTrue(
            revealElement(entry(named: discordEntryTitle)),
            "Old group did not render, so its contents could not be checked"
        )
        XCTAssertFalse(
            entry(named: twitterEntryTitle).exists,
            "Entry moved from the search results is still in its old group"
        )
    }

    func testContextMenuMergeCombinesTwoEntriesAndRecyclesTheOther() {
        unlockSuccessfully()
        openGroup(named: socialGroupName)
        revealContextMenuButton(
            rowNamed: twitterEntryTitle, identifier: "entry-row.merge-context", preferredIdentifier: "entry.navlink"
        ).tap()

        let target = app.buttons.matching(identifier: "entry-merge.target")
            .matching(NSPredicate(format: "label CONTAINS %@", discordEntryTitle)).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: Self.ciElementTimeout), "The merge picker did not list the other entry")
        target.tap()

        let takePassword = app.buttons["entry-merge.password.take"]
        XCTAssertTrue(revealElement(takePassword), "The review did not offer the differing passwords")
        takePassword.tap()
        XCTAssertTrue(takePassword.isSelected, "Choosing a password did not select it")
        app.buttons["entry-merge.confirm"].tap()
        waitForAutosaveAttempt()

        XCTAssertTrue(revealElement(entry(named: discordEntryTitle)), "The kept entry is gone")
        XCTAssertTrue(
            entry(named: twitterEntryTitle).waitForNonExistence(timeout: Self.ciElementTimeout),
            "The merged entry was not recycled"
        )
    }
}

/// Selection mode (#186): Select Entries on an entry's long-press menu turns
/// the rows into toggles and shows the selection controls, whose Move to Group
/// sends everything picked to one destination. Leaving the mode comes first in
/// the same launch, since it must change nothing.
@MainActor
final class EntrySelectionMoveUITests: EntryEditUITestCase {
    func testSelectedEntriesMoveTogetherAndCancelLeavesThemInPlace() {
        unlockSuccessfully()
        openGroup(named: socialGroupName)

        let cancelButton = app.buttons["entry-selection.cancel"]

        beginSelection(onRowNamed: twitterEntryTitle)
        assertSelectionCount(1)
        cancelButton.tap()
        XCTAssertTrue(
            cancelButton.waitForNonExistence(timeout: Self.ciElementTimeout),
            "Cancel did not leave selection mode"
        )
        XCTAssertTrue(entry(named: twitterEntryTitle).exists, "Cancelling the selection moved an entry")

        beginSelection(onRowNamed: twitterEntryTitle)
        tapElement(entry(named: discordEntryTitle))
        assertSelectionCount(2, "Tapping a row in selection mode did not select it")

        app.buttons["entry-selection.move"].tap()
        let destination = moveDestination(named: workGroupName)
        XCTAssertTrue(
            destination.waitForExistence(timeout: Self.ciElementTimeout),
            "Move destination picker did not present for the selection"
        )
        destination.tap()
        waitForAutosaveAttempt()

        XCTAssertTrue(
            cancelButton.waitForNonExistence(timeout: Self.ciElementTimeout),
            "Moving the selection did not leave selection mode"
        )
        // Anchored on a sibling that stays put, so a group that simply has not
        // rendered yet cannot read as a successful move.
        XCTAssertTrue(
            revealElement(entry(named: "Offline Key")),
            "Old group did not render, so its contents could not be checked"
        )
        XCTAssertFalse(entry(named: twitterEntryTitle).exists, "A moved entry is still in its old group")
        XCTAssertFalse(entry(named: discordEntryTitle).exists, "A moved entry is still in its old group")

        tapBackButton()
        openGroup(named: workGroupName)
        XCTAssertTrue(revealElement(entry(named: twitterEntryTitle)), "A selected entry did not land in the chosen group")
        XCTAssertTrue(revealElement(entry(named: discordEntryTitle)), "A selected entry did not land in the chosen group")
    }

    /// iOS 26 and later show the count as the navigation title ("2 Selected");
    /// earlier releases keep it in the selection bar.
    private func assertSelectionCount(
        _ count: Int,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if #available(iOS 26.0, *) {
            XCTAssertTrue(
                app.navigationBars.staticTexts["\(count) Selected"].waitForExistence(timeout: Self.ciElementTimeout),
                message,
                file: file,
                line: line
            )
        } else {
            XCTAssertEqual(
                app.staticTexts["entry-selection.count"].label,
                count == 1 ? "1 entry" : "\(count) entries",
                message,
                file: file,
                line: line
            )
        }
    }

    private func beginSelection(onRowNamed name: String, file: StaticString = #filePath, line: UInt = #line) {
        revealContextMenuButton(
            rowNamed: name,
            identifier: "entry-row.select-context",
            preferredIdentifier: "entry.navlink",
            file: file,
            line: line
        ).tap()
        XCTAssertTrue(
            app.buttons["entry-selection.cancel"].waitForExistence(timeout: Self.ciElementTimeout),
            "Select Entries did not start selection mode",
            file: file,
            line: line
        )
    }
}

@MainActor
final class EntryEditEdgeUITests: EntryEditUITestCase {
    func testCreateGroupDuplicateShowsErrorAndDoesNotAddSecondGroup() {
        unlockSuccessfully()

        openGroup(named: workGroupName)
        createGroup(named: "UI Duplicate Group")
        waitForAutosaveAttempt()

        createGroup(named: "ui duplicate group", expectSuccess: false)

        let duplicateAlert = app.alerts["Couldn’t Create Group"]
        XCTAssertTrue(duplicateAlert.waitForExistence(timeout: 5))
        XCTAssertTrue(duplicateAlert.staticTexts["\"ui duplicate group\" already exists in this group."].exists)
        duplicateAlert.buttons["OK"].tap()

        app.buttons["group-create.cancel"].tap()

        let createdGroups = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'group.navlink' AND label CONTAINS[c] %@", "UI Duplicate Group")
        ).allElementsBoundByIndex.filter(\.exists)
        XCTAssertEqual(createdGroups.count, 1)
    }

    func testDiscardUnsavedEditPromptsConfirmation() {
        unlockSuccessfully()

        openGroup(named: workGroupName)
        tapAddEntry()

        let titleField = app.textFields["entry-edit.title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        replaceText(in: titleField, with: "Discard Me")

        let cancelButton = app.buttons["entry-edit.cancel"]
        cancelButton.tap()

        let discardAlert = app.alerts["Discard changes?"]
        XCTAssertTrue(discardAlert.waitForExistence(timeout: 5))
        discardAlert.buttons["Keep Editing"].tap()

        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        cancelButton.tap()
        XCTAssertTrue(discardAlert.waitForExistence(timeout: 5))
        discardAlert.buttons["Discard Changes"].tap()

        XCTAssertTrue(app.buttons["entry-list.add-entry"].waitForExistence(timeout: 5))
        XCTAssertFalse(waitForUnsavedIndicator(isPresent: true, timeout: 1))
        XCTAssertFalse(revealElement(entry(named: "Discard Me")))
    }

    func testPassphraseGeneratorUsesAndPersistsSuggestedValue() {
        unlockSuccessfully()

        openPassphraseWorkGroup()
        tapAddEntry()

        let titleField = app.textFields["entry-edit.title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        replaceText(in: titleField, with: generatedPasswordEntryTitle)

        let generatorButton = app.buttons["entry-edit.password-generator-button"]
        XCTAssertTrue(generatorButton.waitForExistence(timeout: 5))
        generatorButton.tap()

        let passphrase = app.buttons["Passphrase"]
        XCTAssertTrue(revealElement(passphrase))
        passphrase.tap()
        let separator = app.textFields["password-generator.separator"]
        replaceText(in: separator, with: "::")

        // The generator sheet is a tall Form; on compact devices (iPhone SE)
        // the Regenerate / Use Password buttons sit below the fold and aren't
        // in the accessibility tree until scrolled into view.
        let regenerateButton = app.buttons["password-generator.regenerate"]
        XCTAssertTrue(revealElement(regenerateButton), "Regenerate button was not reachable")
        regenerateButton.tap()
        let suggestion = app.staticTexts["password-generator.password"]
        XCTAssertTrue(revealElement(suggestion), "Generated password suggestion was not visible")
        let generatedPassword = suggestion.label
        XCTAssertTrue((4...12).contains(generatedPassword.components(separatedBy: "::").count))

        let useButton = app.buttons["password-generator.use"]
        XCTAssertTrue(revealElement(useButton), "Use Password button was not reachable")
        useButton.tap()

        let passwordField = app.textFields["entry-edit.password-field"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 5))
        let passwordValue = passwordField.value as? String
        XCTAssertNotNil(passwordValue)
        XCTAssertFalse(passwordValue?.isEmpty ?? true)
        XCTAssertEqual(passwordValue, generatedPassword, "Use did not transfer the displayed suggestion to the editor")

        app.buttons["entry-edit.save"].tap()
        XCTAssertTrue(waitForElementToDisappear(app.buttons["entry-edit.save"], timeout: 10))

        XCTAssertTrue(app.staticTexts["entry-detail.title"].waitForExistence(timeout: 5))
        if usesRegularWidthLayout == false {
            tapBackButton()
        } else {
            revealSidebarIfNeeded()
        }
        lockAndReopenVault()
        openPassphraseWorkGroup()
        openEntry(named: generatedPasswordEntryTitle)
        let revealButton = app.buttons["entry.password.reveal"]
        XCTAssertTrue(revealButton.waitForExistence(timeout: 5))
        tapElement(revealButton)
        XCTAssertTrue(
            app.staticTexts[generatedPassword].waitForExistence(timeout: Self.ciElementTimeout),
            "The saved entry did not retain the generated password after locking and reopening"
        )
    }

    private func openPassphraseWorkGroup() {
        if usesRegularWidthLayout {
            revealSidebarIfNeeded()
            let group = firstRowMatching(name: workGroupName, preferredIdentifier: "group.navlink")
            XCTAssertTrue(revealElement(group))
            tapElement(group)
        } else if app.navigationBars[workGroupName].exists == false {
            openGroup(named: workGroupName)
        }
    }

    func testSaveConflictOffersMergeReloadAndConflictCopy() {
        unlockSuccessfully()

        openEntry(named: discordEntryTitle, inGroup: socialGroupName)
        editCurrentEntryTitle(to: firstConflictDiscordTitle)
        XCTAssertTrue(waitForSaveConflictAlert())

        let mergeButton = app.buttons["save-conflict.merge"].firstMatch
        let reloadButton = app.buttons["save-conflict.reload"].firstMatch
        let saveAsCopyButton = app.buttons["save-conflict.save-as-copy"].firstMatch
        let cancelButton = app.buttons["save-conflict.cancel"].firstMatch
        XCTAssertTrue(reloadButton.waitForExistence(timeout: 5))
        // Merge Changes leads: it is the only option that keeps both sides.
        XCTAssertTrue(mergeButton.exists)
        XCTAssertTrue(saveAsCopyButton.exists)
        XCTAssertTrue(cancelButton.exists)
        reloadButton.tap()

        XCTAssertTrue(app.buttons["entry-list.add-entry"].waitForExistence(timeout: 10))
        XCTAssertFalse(waitForUnsavedIndicator(isPresent: true, timeout: 2))

        openEntry(named: discordEntryTitle, inGroup: socialGroupName)
        editCurrentEntryTitle(to: secondConflictDiscordTitle)
        XCTAssertTrue(waitForSaveConflictAlert())

        XCTAssertTrue(app.buttons["save-conflict.save-as-copy"].firstMatch.waitForExistence(timeout: 5))
        let saveAsCopyConfirmationButton = app.buttons["save-conflict.save-as-copy"].firstMatch
        saveAsCopyConfirmationButton.tap()
        XCTAssertTrue(waitForElementToDisappear(saveAsCopyConfirmationButton, timeout: 10))
        XCTAssertTrue(
            waitForElementToDisappear(app.buttons["entry-edit.save"], timeout: Self.ciElementTimeout),
            "The editor stayed open after saving a conflict copy"
        )
        // The draft stays unsaved until the copy is written.
        waitForAutosaveAttempt()
        XCTAssertTrue(
            waitForUnsavedIndicator(isPresent: false, timeout: Self.ciElementTimeout),
            "Saving a conflict copy left the changes unsaved"
        )
    }

    func testReadOnlyDatabaseHidesEditAffordancesShowsIndicator() {
        unlockSuccessfully()

        let indicator = readOnlyIndicator()
        XCTAssertTrue(indicator.waitForExistence(timeout: 5), "Read-only indicator did not appear")
        XCTAssertFalse(app.buttons["entry-list.add-entry"].exists)

        let groupLink = app.descendants(matching: .any).matching(identifier: "group.navlink").firstMatch
        let entryLink = app.descendants(matching: .any).matching(identifier: "entry.navlink").firstMatch
        XCTAssertTrue(
            groupLink.waitForExistence(timeout: 10) || entryLink.waitForExistence(timeout: 10),
            "Read-only database never showed any group or entry navigation links"
        )

        openEntry(named: "GitHub", inGroup: workGroupName)
        XCTAssertFalse(app.buttons["entry-detail.edit"].waitForExistence(timeout: 3))
        XCTAssertTrue(indicator.waitForExistence(timeout: 2), "Read-only indicator missing on entry detail")
    }

    func testReadOnlyDatabaseDisabledOnNextLaunchRestoresEditAffordances() {
        unlockSuccessfully()

        XCTAssertTrue(readOnlyIndicator().waitForExistence(timeout: 5), "Read-only indicator did not appear")

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "UI_TEST_DATABASE_READ_ONLY")
        app.launch()
        app.activate()
        _ = app.wait(for: .runningForeground, timeout: 30)
        XCTAssertTrue(waitForDatabaseList(timeout: 10), "Database list did not appear after relaunching without read-only mode")
        unlockSuccessfully()

        XCTAssertTrue(
            waitForElementToDisappear(readOnlyIndicator(), timeout: 5),
            "Read-only indicator should disappear after turning editing back on"
        )
        XCTAssertTrue(
            app.buttons["entry-list.add-entry"].waitForExistence(timeout: 5),
            "Add entry button should return after turning read-only off"
        )
    }
}

@MainActor
final class EntryCreateFocusUITests: EntryEditUITestCase {
    override var databaseFixtureName: String { "kitchen-sink" }

    func testNewEntryBelowTheFoldOpensWithoutSearching() {
        unlockSuccessfully()
        selectDatabaseView(.allEntries)
        selectSortOption("Title")
        selectSortOption("Ascending")
        createEntry(title: "ZZZ Newly Saved Entry", username: "new-entry-user", password: nil)

        let title = app.staticTexts["entry-detail.title"]
        XCTAssertTrue(title.waitForExistence(timeout: Self.ciElementTimeout))
        XCTAssertEqual(title.label, "ZZZ Newly Saved Entry")
        XCTAssertTrue(app.buttons["entry.copy.username"].exists)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "newly-created-entry-detail"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
