import XCTest

final class TourProtectedFieldsUITests: TourUITestCase {
    override var seeds: [DatabaseFixture] { [Self.tourFixture] }

    func testProtectedFields() {
        unlockSuccessfully()
        step("protected", "hidden in the list and the entry until revealed") {
            openGroup(named: "Protected")
            try check(exposed(TourFixture.secrets).isEmpty, "the entry list shows \(exposed(TourFixture.secrets))")
            openEntry(named: TourFixture.hiddenEntry)
            try need(app.staticTexts["entry-detail.title"], "entry detail")
            try check(exposed(TourFixture.secrets).isEmpty, "the entry shows \(exposed(TourFixture.secrets))")
            let identifiers = Set(app.buttons.allElementsBoundByIndex.map(\.identifier).filter { $0.hasSuffix(".reveal") })
            for identifier in identifiers.sorted() {
                let reveal = app.buttons[identifier].firstMatch
                if revealElement(reveal) { tapElement(reveal) }
            }
            try check(poll(5) { exposed(TourFixture.current) == TourFixture.current }, "revealing shows only \(exposed(TourFixture.current))")
            return "nothing readable before the reveal; \(identifiers.count) controls reveal the values"
        }
        step("protected", "hidden again in the history") {
            tapBackButton()
            openEntry(named: TourFixture.hiddenEntry)
            let history = app.buttons["entry-detail.history"]
            try check(revealElement(history), "no History row")
            tapElement(history)
            tapElement(try need(app.buttons["entry-history.version.0"], "a history version"))
            pause(1)
            let shown = exposed(TourFixture.secrets)
            try check(shown.isEmpty, "the history version shows \(shown)")
            tapBackButton()
            try need(app.buttons["entry-history.done"], "History's Done button").tap()
            return "the earlier version shows no protected value"
        }
        step("protected", "search finds them without showing them") {
            selectDatabaseView(.groups)
            searchForEntries(matching: "secret-user")
            let hit = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier IN {'search.entry.navlink', 'entry.navlink'} AND label CONTAINS %@", TourFixture.hiddenEntry)
            ).firstMatch
            try need(hit, "a hit for the protected user name")
            let shown = exposed(TourFixture.current)
            dismissSearch()
            try check(shown.isEmpty, "the results show \(shown)")
            return "finds \(TourFixture.hiddenEntry), shows no value"
        }
        step("protected", "Search Protected Fields off") {
            app.terminate()
            app.launch()
            try openSettingsPage("settings.security.link")
            setSwitch(try toggle("settings.security.search-protected-fields-toggle"), isOn: false)
            try closeSettings()
            unlockSuccessfully()
            let hidden = searchHits("secret-user")
            let plain = searchHits("plain-user")
            // The preference outlives the test.
            app.terminate()
            app.launch()
            try openSettingsPage("settings.security.link")
            setSwitch(try toggle("settings.security.search-protected-fields-toggle"), isOn: true)
            try closeSettings()
            try check(hidden.isEmpty, "'secret-user' still finds \(hidden)")
            try check(plain.contains { $0.contains("Plain Bits") }, "'plain-user' finds \(plain)")
            return "the protected user name is not found, an ordinary one is"
        }
    }
}

final class TourPendingAuthenticationUITests: TourUITestCase {
    override var seeds: [DatabaseFixture] { [Self.tourFixture] }

    override func configureLaunch(app: XCUIApplication) throws {
        try super.configureLaunch(app: app)
        app.launchEnvironment["UI_TEST_DEVICE_OWNER_AUTH_PENDING"] = "1"
    }

    func testRevealWaitsForAuthentication() {
        unlockSuccessfully()
        step("grace", "revealing waits for Face ID or the passcode") {
            openGroup(named: "Protected")
            openEntry(named: TourFixture.hiddenEntry)
            try need(app.staticTexts["entry-detail.title"], "entry detail")
            let reveals = app.buttons.allElementsBoundByIndex.filter { $0.identifier.hasSuffix(".reveal") && $0.isHittable }
            try check(!reveals.isEmpty, "no reveal controls")
            for reveal in reveals { reveal.tap() }
            pause(2)
            let shown = exposed(TourFixture.secrets)
            try check(shown.isEmpty, "shown without authentication: \(shown)")
            return "\(reveals.count) reveal controls showed nothing while authentication was pending"
        }
    }
}

final class TourPasskeyExportUITests: TourUITestCase {
    override var seeds: [DatabaseFixture] { [Self.tourFixture] }

    func testExportConfirmation() {
        unlockSuccessfully()
        step("passkeys", "Export to Another App asks for confirmation") {
            openDatabaseDetailsFromVault()
            let export = any("database-details.export-to-another-app")
            guard #available(iOS 26, *) else {
                try need(any("database-details.import-passwords"), "Import Passwords")
                app.swipeUp()
                try check(!export.exists, "offered where the system cannot exchange credentials")
                return "not offered before iOS 26, which has no credential exchange"
            }
            try scrolledIntoView(export, "Export to Another App in Database Details")
            tapElement(export)
            let confirm = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Export' AND identifier != 'database-details.export-to-another-app'"))
            try check(poll { confirm.allElementsBoundByIndex.contains(where: \.isHittable) }, "no confirmation: \(alertTexts())")
            attachScreen("export to another app confirmation")
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.exists { cancel.tap() }
            return "the export was offered; the system picker beyond it needs a person"
        }
    }
}

final class TourWhatsNewUITests: TourUITestCase {
    func testWhatsNewOnFirstLaunch() {
        step("whatsnew", "shows once after an update") {
            relaunchAsUser(arguments: ["-KeeForge.whatsNew.presentedVersions", "(\"1.0.0\")"])
            let title = any("whats-new.title")
            try need(title, "What's New on the first launch")
            let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'whats-new.feature.'")).count
            try check(rows > 0, "What's New lists no feature")
            attachScreen("what's new")
            app.buttons["whats-new.done"].tap()
            try check(title.waitForNonExistence(timeout: 5), "Done did not close What's New")
            // Marked as presented, as the first launch stores it.
            relaunchAsUser()
            pause(3)
            dismissWhatsNew()
            relaunchAsUser()
            try check(!title.waitForExistence(timeout: 4), "What's New came back on a later launch")
            return "\(rows) features, then not again"
        }
    }
}
