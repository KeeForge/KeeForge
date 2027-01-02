import XCTest

final class TourSettingsUITests: TourUITestCase {
    // The generator keeps its options, so an earlier run's excluded characters would still be in the field.
    override func configureLaunch(app: XCUIApplication) throws {
        try super.configureLaunch(app: app)
        app.launchArguments += ["-KeeForge.passwordGeneratorOptions", "<>"]
    }

    override func recoverAfterFailedStep() {
        app.terminate()
        app.launch()
    }

    func testGeneratorSettingsAndStrength() {
        step("gen", "excluded characters never appear") {
            tapElement(try need(app.buttons["database.password-generator.button"], "die button in the database list"))
            tapElement(try need(app.segmentedControls["password-generator.mode"].buttons["Password"].firstMatch, "the Password mode"))
            let password = try need(any("password-generator.password"), "generated password")
            @MainActor func value() -> String { (password.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? password.label }
            let excluded = "aeiou0123456789"
            let field = app.textFields["password-generator.excluded-characters"]
            try scrolledIntoView(field, "the Exclude field")
            replaceText(in: field, with: excluded)
            field.typeText("\n")
            let regenerate = any("password-generator.regenerate")
            _ = revealElement(regenerate, direction: .down)
            var samples: Set<String> = []
            for _ in 0..<5 {
                tapElement(regenerate)
                pause(0.5)
                samples.insert(value())
            }
            let offending = samples.filter { $0.rangeOfCharacter(from: CharacterSet(charactersIn: excluded)) != nil }
            try check(samples.count > 1, "Regenerate gave no new password: \(samples)")
            try check(offending.isEmpty, "excluded characters appear in \(offending)")
            try need(app.navigationBars.buttons["Close"].firstMatch, "Close").tap()
            return "\(samples.count) different passwords, none with '\(excluded)'"
        }
        step("grace", "the grace period starts at Always Ask") {
            try openSettingsPage("settings.security.link")
            let picker = try need(any("settings.security.authentication-grace-picker"), "grace period picker")
            let shown = "\(picker.label) \(picker.value ?? "")"
            leaveSettingsPage()
            try check(shown.contains("Always Ask"), "shows '\(shown)'")
            return shown
        }
        step("rec", "Hide During Screen Recording turns off and on") {
            try openSettingsPage("settings.privacy.link")
            let hide = try toggle("settings.block-screen-capture.toggle")
            let initial = hide.value as? String == "1"
            setSwitch(hide, isOn: !initial)
            setSwitch(hide, isOn: initial)
            leaveSettingsPage()
            return "starts \(initial ? "on" : "off"), switches both ways (recording itself needs a person)"
        }
        step("strength", "meters show in a group, All Entries and search") {
            try openSettingsPage("settings.display.link")
            setSwitch(try toggle("settings.display.password-strength-toggle"), isOn: true)
            try closeSettings()
            unlockSuccessfully()
            @MainActor func meters() -> Int { app.descendants(matching: .any).matching(identifier: "entry-row.strength").count }
            openGroup(named: workGroupName)
            try check(poll { meters() > 0 }, "no meter in Work")
            let work = meters()
            selectDatabaseView(.allEntries)
            try check(poll { meters() > work }, "All Entries shows \(meters()) meters, Work \(work)")
            let all = meters()
            selectDatabaseView(.groups)
            searchForEntries(matching: "Twitter")
            try check(poll { meters() > 0 }, "no meter in search results")
            dismissSearch()
            return "\(work) in Work, \(all) in All Entries, and in search"
        }
    }
}

final class TourSortUITests: TourUITestCase {
    override var seeds: [DatabaseFixture] { [Self.tourFixture] }

    func testDatabaseOrder() {
        unlockSuccessfully()
        step("order", "Database Order lists entries as the file does") {
            openGroup(named: "Logins")
            let byTitle = entryTitles()
            try check(byTitle == TourFixture.loginsInFileOrder.sorted(), "title order is \(byTitle)")
            selectSortOption("Database Order")
            try check(poll { entryTitles() == TourFixture.loginsInFileOrder }, "Database Order is \(entryTitles())")
            return "\(byTitle) by title, \(entryTitles()) in Database Order"
        }
        step("order", "Database Order lists groups as the file does") {
            selectDatabaseView(.groups)
            let expected = ["Protected", "Logins", "SSH", "Passkeys"]
            try check(poll { groupTitles() == expected }, "groups are \(groupTitles()), the file has \(expected)")
            return "\(groupTitles())"
        }
        step("order", "a new entry goes last and stays there after reopening") {
            openGroup(named: "Logins")
            createEntry(title: "Bravo Login", username: nil, password: nil)
            tapBackButton()
            let expected = TourFixture.loginsInFileOrder + ["Bravo Login"]
            try check(poll { entryTitles() == expected }, "after adding: \(entryTitles())")
            lockAndReopenVault()
            if !app.navigationBars["Logins"].exists { openGroup(named: "Logins") }
            selectSortOption("Database Order")
            try check(poll { entryTitles() == expected }, "after reopening: \(entryTitles())")
            return "\(entryTitles())"
        }
    }
}

final class TourTemplatesUITests: TourUITestCase {
    func testTemplates() {
        unlockSuccessfully()
        openGroup(named: workGroupName)
        step("templates", "Credit Card") {
            try create("Credit Card", fields: ["CardNumber", "CardHolderName", "Expiry", "CVV", "PIN"], protected: [0, 3, 4])
        }
        step("templates", "Bank Account") {
            try create("Bank Account", fields: ["AccountHolderName", "BankName", "AccountNumber", "IBAN", "BIC", "PIN"], protected: [2, 3, 5])
        }
        step("templates", "Identity Document") {
            try create("Identity Document", fields: ["Name", "DocumentNumber", "IssuingAuthority", "IssueDate", "Expiry"], protected: [1])
        }
        step("templates", "Secure Note") {
            try create("Secure Note", fields: [], protected: [])
        }
    }

    /// Fills only the template's first field, so the others are empty and must not be saved.
    private func create(_ template: String, fields: [String], protected: [Int]) throws -> String {
        let value = "4111111111111111"
        tapAddEntry()
        tapElement(try need(any("entry-edit.template"), "Type picker"))
        tapElement(try need(app.buttons[template].firstMatch, "\(template) in the Type menu"))
        let names = (0..<fields.count).map { app.textFields["entry-edit.custom-field.name-field.\($0)"] }
        try check(poll { names.allSatisfy(\.exists) }, "\(template) did not add its \(fields.count) fields")
        let shown = names.map { $0.value as? String ?? "" }
        try check(shown == fields, "fields are \(shown)")
        let secure = (0..<fields.count).filter { app.secureTextFields["entry-edit.custom-field.value-field.\($0)"].exists }
        try check(secure == protected, "protected fields are \(secure.map { fields[$0] })")

        let title = "Tour \(template)"
        replaceText(in: try need(app.textFields["entry-edit.title-field"], "title field"), with: title)
        if !fields.isEmpty {
            let first = any("entry-edit.custom-field.value-field.0")
            try check(revealFormElement(first), "the first field is not reachable")
            tapElement(first)
            first.typeText(value)
        }
        let save = app.buttons["entry-edit.save"]
        save.tap()
        try check(waitForSaveCompletion(saveButton: save, timeout: 20), "the editor did not close: \(alertTexts())")

        if !protected.isEmpty { declineSavingPassword() }
        try need(app.staticTexts["entry-detail.title"], "the new entry's detail")
        let detail = labels(of: app.staticTexts)
        let saved = fields.filter(detail.contains)
        try check(saved == Array(fields.prefix(1)), "the entry shows the fields \(saved)")
        let hidden = protected.contains(0)
        try check(detail.contains(value) == (!fields.isEmpty && !hidden), "\(fields.first ?? "") is \(hidden ? "readable" : "not shown") in the entry")
        let decline = app.buttons["Not Now"].firstMatch
        if decline.exists { decline.tap() }
        tapBackButton()
        return fields.isEmpty ? "saved without extra fields" : "\(protected.map { fields[$0] }) protected; only the filled \(saved) was saved"
    }
}
