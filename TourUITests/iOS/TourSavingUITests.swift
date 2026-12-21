import XCTest

final class TourRepeatedSavesUITests: TourUITestCase {
    func testRepeatedSavesSurviveARelaunch() {
        unlockSuccessfully()
        step("resave", "create, rename and delete in a row") {
            openGroup(named: workGroupName)
            for title in ["Tour One", "Tour Two", "Tour Three"] {
                createEntry(title: title, username: "user", password: "tour-password")
                tapBackButton()
            }
            openEntry(named: "Tour One")
            editCurrentEntryTitle(to: "Tour One Edited")
            tapBackButton()
            openEntry(named: "Tour Three")
            openEditorDeleteDialog()
            tapElement(try need(app.buttons["Move to Recycle Bin"].firstMatch, "Move to Recycle Bin"))
            try check(poll { !entryTitles().contains("Tour Three") && entryTitles().contains("Tour One Edited") }, "Work lists \(entryTitles())")
            return "Work lists \(entryTitles())"
        }
        step("resave", "restore and move") {
            selectDatabaseView(.recycleBin)
            revealContextMenuButton(rowNamed: "Tour Three", identifier: "entry-row.restore-context", preferredIdentifier: "entry.navlink").tap()
            try check(poll { !entry(named: "Tour Three").exists }, "Tour Three stayed in the Recycle Bin")
            selectDatabaseView(.groups)
            openGroup(named: workGroupName)
            try need(entry(named: "Tour Three"), "the restored entry in Work")
            revealContextMenuButton(rowNamed: "Tour Two", identifier: "entry-row.move-context", preferredIdentifier: "entry.navlink").tap()
            tapElement(try need(moveDestination(named: socialGroupName), "Social in the move picker"))
            try check(poll { !entry(named: "Tour Two").exists }, "Tour Two stayed in Work")
            return "Tour Three back in Work, Tour Two moved to Social"
        }
        step("resave", "everything is there after quitting") {
            waitForAutosaveAttempt()
            relaunchAsUser()
            dismissWhatsNew()
            unlockSuccessfully()
            pause(2)
            try check(alertTexts().isEmpty, "alerts after reopening: \(alertTexts())")
            openGroup(named: workGroupName)
            try check(poll { entryTitles().contains("Tour One Edited") && entryTitles().contains("Tour Three") }, "Work lists \(entryTitles())")
            let work = entryTitles()
            selectDatabaseView(.groups)
            openGroup(named: socialGroupName)
            try check(poll { entryTitles().contains("Tour Two") }, "Social lists \(entryTitles())")
            return "Work \(work), Social \(entryTitles()), no alert"
        }
    }
}

final class TourUnsavedExportUITests: TourUITestCase {
    override func configureLaunch(app: XCUIApplication) throws {
        try super.configureLaunch(app: app)
        app.launchEnvironment["UI_TEST_LOCAL_SAVE_CONFLICT_COUNT"] = "1"
    }

    func testExportUnsavedChanges() {
        unlockSuccessfully()
        step("snapshot", "Database Details exports unsaved changes") {
            openGroup(named: workGroupName)
            tapAddEntry()
            replaceText(in: try need(app.textFields["entry-edit.title-field"], "title field"), with: "Tour Unsaved Entry")
            app.buttons["entry-edit.save"].tap()
            tapElement(try need(app.buttons["save-conflict.cancel"].firstMatch, "Save Conflict's Cancel", timeout: 20))
            // Nothing was written, so the editor stays open on the entry until it is closed.
            app.buttons["entry-edit.cancel"].tap()
            let discard = app.alerts["Discard changes?"].buttons["Discard Changes"]
            if discard.waitForExistence(timeout: 3) { discard.tap() }
            try check(app.buttons["entry-edit.save"].waitForNonExistence(timeout: 10), "the editor stayed open")
            if app.staticTexts["entry-detail.title"].exists { tapBackButton() }
            selectDatabaseView(.groups)
            openDatabaseDetailsFromVault()
            let export = any("database-details.local-recovery.export-draft")
            try check(revealElement(export), "no Export Unsaved Changes in Database Details")
            tapElement(export)
            tapElement(try need(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Save to Files'")).firstMatch,
                                "Save to Files in the share sheet", timeout: 20))
            let save = app.buttons.matching(NSPredicate(format: "label IN {'Save', 'Move', 'Export'}"))
            try check(poll(20) { save.allElementsBoundByIndex.contains(where: \.isHittable) }, "the system save sheet did not open")
            attachScreen("export picker")
            save.allElementsBoundByIndex.last(where: \.isHittable)?.tap()
            try check(poll(15) { export.exists && export.isHittable }, "Database Details did not come back after saving")
            try check(alertTexts().isEmpty, "alerts after exporting: \(alertTexts())")
            return "saved with Save to Files in the share sheet (the Mac tour reads an exported file back)"
        }
    }
}

final class TourRemovedDatabaseUITests: TourUITestCase {
    override var seeds: [DatabaseFixture] {
        ["keep", "gone"].map {
            DatabaseFixture(resourceName: "test", injectedFilename: "\($0).kdbx", disposition: .documentsUnregistered)
        }
    }

    func testRemovedDatabaseStaysRemoved() {
        step("removed", "a removed database stays removed") {
            let gone = databaseRow(containing: "gone")
            try need(gone, "gone.kdbx, found in KeeForge's Documents folder", timeout: 20)
            gone.press(forDuration: 1.2)
            tapElement(try need(app.buttons["Remove"].firstMatch, "Remove in the row menu"))
            let confirm = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove'"))
            pause(1)
            confirm.allElementsBoundByIndex.last(where: \.isHittable)?.tap()
            @MainActor func rows() -> [String] { labels(of: app.buttons.matching(identifier: "database.row")) }
            try check(poll { !rows().contains { $0.contains("gone") } }, "still listed after Remove: \(rows())")
            for launch in 1...2 {
                relaunchAsUser()
                dismissWhatsNew()
                try check(poll { rows().contains { $0.contains("keep") } }, "keep.kdbx is missing after launch \(launch): \(rows())")
                pause(3)
                try check(!rows().contains { $0.contains("gone") }, "came back on launch \(launch): \(rows())")
            }
            return "not listed after two launches"
        }
    }
}
