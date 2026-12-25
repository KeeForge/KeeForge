import XCTest

final class MacTourProtectedFieldsUITests: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [Self.tourFixture] }
    override var preferences: [String] { ["-KeeForge.macMenuBarQuickAccess", "YES"] }

    func testProtectedFields() {
        unlockSuccessfully()
        step("protected", "hidden in the list and the entry until revealed") {
            openGroup(named: "Protected")
            try check(exposed(TourFixture.secrets).isEmpty, "the entry list shows \(exposed(TourFixture.secrets))")
            openEntry(named: TourFixture.hiddenEntry)
            try check(exposed(TourFixture.secrets).isEmpty, "the entry shows \(exposed(TourFixture.secrets))")
            let count = reveal(in: databaseWindow)
            try check(poll(5) { exposed(TourFixture.current) == TourFixture.current }, "revealing shows only \(exposed(TourFixture.current))")
            openEntry(named: "Plain Bits")
            openEntry(named: TourFixture.hiddenEntry)
            try check(exposed(TourFixture.secrets).isEmpty, "coming back to the entry shows \(exposed(TourFixture.secrets))")
            return "\(count) controls reveal the values, and leaving the entry hides them again"
        }
        step("protected", "hidden again in the history") {
            let history = any("entry-detail.history")
            scrollIntoView(history)
            history.click()
            let sheet = try need(databaseWindow.sheets.firstMatch, "the History sheet")
            try need(sheet.descendants(matching: .any).matching(identifier: "entry-history.version.0").firstMatch, "a history version").click()
            pause(1)
            let shown = exposed(TourFixture.secrets)
            let done = sheet.buttons["entry-history.done"].firstMatch
            if done.exists { done.click() } else { app.typeKey(.escape, modifierFlags: []) }
            try check(shown.isEmpty, "the history version shows \(shown)")
            return "the earlier version shows no protected value"
        }
        step("protected", "search finds them without showing them") {
            let hits = try searchHits("secret-user")
            let shown = exposed(TourFixture.current)
            clearSearch()
            try check(hits == [TourFixture.hiddenEntry], "'secret-user' finds \(hits)")
            try check(shown.isEmpty, "the results show \(shown)")
            return "finds \(hits), shows no value"
        }
        step("protected", "Quick Search finds them without showing them") {
            try need(app.statusItems["menu-bar.quick-search.status-item"].firstMatch, "the menu bar item").click()
            let panel = try need(app.dialogs["quick-search.panel"].firstMatch, "the Quick Search panel")
            try need(panel.textFields["quick-search.field"].firstMatch, "its field").typeText("secret-user")
            let row = panel.descendants(matching: .any).matching(identifier: "quick-search.row").firstMatch
            let found = row.waitForExistence(timeout: 5)
            let shown = exposed(TourFixture.current)
            app.typeKey(.escape, modifierFlags: [])
            try check(found, "'secret-user' finds nothing")
            try check(shown.isEmpty, "the panel shows \(shown)")
            return "finds it, shows no value"
        }
        step("protected", "Search Protected Fields off") {
            try openSettings("Security")
            try setSettingsSwitch("settings.security.search-protected-fields-toggle", on: false)
            closeSettings()
            databaseWindow.click()
            let hidden = try searchHits("secret-user")
            let plain = try searchHits("plain-user")
            clearSearch()
            // The preference outlives the test.
            try openSettings("Security")
            try setSettingsSwitch("settings.security.search-protected-fields-toggle", on: true)
            closeSettings()
            try check(hidden.isEmpty, "'secret-user' still finds \(hidden)")
            try check(plain == ["Plain Bits"], "'plain-user' finds \(plain)")
            return "the protected user name is not found, an ordinary one is"
        }
    }
}

final class MacTourPendingAuthenticationUITests: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [Self.tourFixture] }
    override var preferences: [String] { ["-KeeForge.authenticationGracePeriod", "alwaysAsk"] }

    override func configureLaunch(app: XCUIApplication) throws {
        app.launchEnvironment["UI_TEST_DEVICE_OWNER_AUTH_PENDING"] = "1"
    }

    func testRevealWaitsForAuthentication() {
        unlockSuccessfully()
        step("grace", "with Always Ask, revealing waits for Touch ID") {
            openGroup(named: "Protected")
            openEntry(named: TourFixture.hiddenEntry)
            let count = reveal(in: databaseWindow)
            try check(count > 0, "no reveal controls")
            pause(2)
            let shown = exposed(TourFixture.secrets)
            try check(shown.isEmpty, "shown without authentication: \(shown)")
            return "\(count) reveal controls showed nothing while authentication was pending"
        }
    }
}

final class MacTourListsUITests: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [Self.tourFixture] }

    func testSortStrengthAndCodes() {
        unlockSuccessfully()
        step("order", "Database Order lists entries as the file does") {
            openGroup(named: "Logins")
            try check(poll { titles("entry.navlink") == TourFixture.loginsInFileOrder.sorted() }, "title order is \(titles("entry.navlink"))")
            let sort = any("sort.menu")
            try need(sort, "the Sort menu").click()
            try need(app.menuItems["Database Order"].firstMatch, "Database Order").click()
            try check(poll { titles("entry.navlink") == TourFixture.loginsInFileOrder }, "Database Order is \(titles("entry.navlink"))")
            return "\(titles("entry.navlink"))"
        }
        step("order", "Database Order lists groups as the file does") {
            let expected = ["Protected", "Logins", "SSH", "Passkeys"]
            let groups = titles("group.navlink").filter(expected.contains)
            try check(groups == expected, "groups are \(groups), the file has \(expected)")
            return "\(groups)"
        }
        step("codes", "a group's list shows a live code and copies it") {
            openGroup(named: "Logins")
            let code = databaseWindow.descendants(matching: .any).matching(identifier: "verification-code-row.copy").firstMatch
            try need(code, "a code in the entry list")
            NSPasteboard.general.clearContents()
            code.click()
            var copied = ""
            try check(poll(5) {
                copied = NSPasteboard.general.string(forType: .string) ?? ""
                return copied.range(of: #"^\d{6}$"#, options: .regularExpression) != nil
            }, "the clipboard holds '\(copied)'")
            return "copied a six-digit code"
        }
        step("grace", "the grace period starts at Never Ask") {
            try openSettings("Security")
            let picker = settingsWindow.popUpButtons["settings.security.authentication-grace-picker"].firstMatch
            let shown = displayText(of: try need(picker, "grace period picker")) + " " + (picker.value as? String ?? "")
            closeSettings()
            try check(shown.contains("Never Ask"), "shows '\(shown)'")
            return "Never Ask"
        }
        step("strength", "meters show in a group and All Entries") {
            try openSettings("General")
            try setSettingsSwitch("settings.display.password-strength-toggle", on: true)
            closeSettings()
            @MainActor func meters() -> Int { databaseWindow.descendants(matching: .any).matching(identifier: "entry-row.strength").count }
            openGroup(named: "Logins")
            // The third row shows its verification code instead.
            try check(poll { meters() == 2 }, "\(meters()) meters in Logins")
            let group = meters()
            try showAllEntries()
            try check(poll { meters() > group }, "\(meters()) meters in All Entries")
            return "\(group) in Logins, \(meters()) in All Entries"
        }
        step("passkeys", "Export to Another App asks for confirmation") {
            chooseMenuItem("Export to Another App…", inMenu: "File")
            let sheet = try need(databaseWindow.sheets.firstMatch, "the confirmation")
            let shown = texts(in: sheet)
            let buttons = sheet.buttons.allElementsBoundByIndex.map(\.title)
            app.typeKey(.escape, modifierFlags: [])
            try check(buttons.contains("Cancel") && buttons.count > 1, "the sheet offers \(buttons)")
            return "'\(shown.first ?? "")'; the system picker beyond it needs a person"
        }
    }
}

final class MacTourTemplatesUITests: MacTourUITestCase {
    func testTemplates() {
        unlockSuccessfully()
        openGroup(named: "Work")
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
        let window = databaseWindow
        let title = window.textFields["entry-edit.title-field"].firstMatch
        try check(poll(20) {
            typeCommandShortcut("n")
            return title.waitForExistence(timeout: 2)
        }, "⌘N opened no editor")
        title.click()
        title.typeText("Tour \(template)")
        let picker = any("entry-edit.template")
        scrollIntoView(picker)
        picker.click()
        try need(app.menuItems[template].firstMatch, "\(template) in the Type menu").click()
        let names = (0..<fields.count).map { window.textFields["entry-edit.custom-field.name-field.\($0)"].firstMatch }
        try check(poll { names.allSatisfy(\.exists) }, "\(template) did not add its \(fields.count) fields")
        let shown = names.map { $0.value as? String ?? "" }
        try check(shown == fields, "fields are \(shown)")
        let secure = (0..<fields.count).filter { window.secureTextFields["entry-edit.custom-field.value-field.\($0)"].exists }
        try check(secure == protected, "protected fields are \(secure.map { fields[$0] })")
        if !fields.isEmpty {
            let first = any("entry-edit.custom-field.value-field.0")
            scrollIntoView(first)
            first.click()
            app.typeText("4111111111111111")
        }
        let save = window.buttons["entry-edit.save"].firstMatch
        save.click()
        try check(save.waitForNonExistence(timeout: 20), "the editor did not close")
        try check(waitForDisplayText("Tour \(template)", identifier: "entry-detail.title"), "the new entry is not shown")
        let detail = texts(in: window)
        let saved = fields.filter(detail.contains)
        try check(saved == Array(fields.prefix(1)), "the entry shows the fields \(saved)")
        let hidden = protected.contains(0)
        try check(detail.contains("4111111111111111") == (!fields.isEmpty && !hidden), "\(fields.first ?? "") is \(hidden ? "readable" : "not shown")")
        return fields.isEmpty ? "saved without extra fields" : "\(protected.map { fields[$0] }) protected; only the filled \(saved) was saved"
    }
}

final class MacTourQuickSearchUITests: MacTourUITestCase {
    override var preferences: [String] { ["-KeeForge.macMenuBarQuickAccess", "YES"] }

    private var panel: XCUIElement { app.dialogs["quick-search.panel"].firstMatch }
    private var rows: [XCUIElement] {
        panel.descendants(matching: .any).matching(identifier: "quick-search.row").allElementsBoundByIndex
    }

    private func openPanel() throws -> XCUIElement {
        try need(app.statusItems["menu-bar.quick-search.status-item"].firstMatch, "the menu bar item").click()
        try need(panel, "the Quick Search panel")
        return try need(panel.textFields["quick-search.field"].firstMatch, "its field")
    }

    func testMemoryAndControlKeys() {
        unlockSuccessfully()
        step("qs", "Control-N and Control-P move the selection") {
            try openPanel().typeText("o")
            try check(poll { rows.count > 2 }, "'o' finds \(rows.count) rows")
            @MainActor func selection() -> Int? { rows.firstIndex(where: \.isSelected) }
            var seen = [selection()]
            for key in ["n", "n", "p"] {
                app.typeKey(key, modifierFlags: .control)
                pause(0.5)
                seen.append(selection())
            }
            try check(seen == [0, 1, 2, 1], "the selection went through \(seen)")
            return "rows 1, 2, 3, then back to 2"
        }
        step("qs", "remembers the search for a minute") {
            app.typeKey(.escape, modifierFlags: [])
            pause(10)
            let soon = try openPanel().value as? String ?? ""
            let count = rows.count
            app.typeKey(.escape, modifierFlags: [])
            pause(63)
            let later = try openPanel().value as? String ?? ""
            app.typeKey(.escape, modifierFlags: [])
            try check(soon == "o" && count > 0, "after 10 seconds the field holds '\(soon)' with \(count) rows")
            try check(later != "o", "after another 63 seconds the search was still there")
            return "kept after 10 seconds, cleared after another 63"
        }
    }
}

final class MacTourSSHAgentUITests: MacTourUITestCase {
    override var databaseFixtures: [DatabaseFixture] { [Self.tourFixture] }

    func testSSHAgent() {
        unlockSuccessfully()
        var socket = ""
        step("ssh", "Settings turns the agent on and offers the key") {
            try openSettings("SSH Agent")
            try setSettingsSwitch("settings.ssh-agent.toggle", on: true)
            pause(1)
            let keys = settingsWindow.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'settings.ssh-agent.key-toggle.'"))
            try need(keys.firstMatch, "the entry's key")
            for key in keys.allElementsBoundByIndex where key.value as? Int == 0 { key.click() }
            socket = texts(in: settingsWindow).first { $0.hasSuffix(".sock") } ?? ""
            try check(!socket.isEmpty, "Settings shows no socket path: \(texts(in: settingsWindow))")
            closeSettings()
            return "\(keys.count) key"
        }
        step("ssh", "ssh lists the key and a signature verifies") {
            let listed = try TourServer.call("ssh-list", ["socket": socket])["keys"] as? [String] ?? []
            try check(listed.count == 1 && listed[0].hasSuffix("keeforge-release-tour"), "the agent lists \(listed)")
            let signed = try TourServer.call("ssh-sign", ["socket": socket])
            try check(signed["verified"] as? Bool == true, "the signature does not verify: \(signed)")
            return "ssh-keygen signed through the agent"
        }
        step("ssh", "locking withdraws the key") {
            frontDatabaseWindow(named: "release-tour")
            try lock()
            let listed = try TourServer.call("ssh-list", ["socket": socket])["keys"] as? [String] ?? []
            try check(listed.isEmpty, "a locked database still offers \(listed)")
            return "no identities"
        }
        step("ssh", "turning it off closes the socket") {
            try openSettings("SSH Agent")
            try setSettingsSwitch("settings.ssh-agent.toggle", on: false)
            closeSettings()
            let reply = try TourServer.call("ssh-list", ["socket": socket])
            try check((reply["status"] as? Int ?? 0) == 2, "ssh-add still reaches an agent: \(reply)")
            return "ssh-add cannot connect"
        }
    }
}
