#if os(macOS)
import AppKit
import XCTest
@testable import KeeForge

@MainActor
final class MacMainMenuTests: XCTestCase {
    func testCompleteMenuContractAndActionOwners() throws {
        let application = NSApplication.shared
        let oldMain = application.mainMenu
        let oldServices = application.servicesMenu
        let oldWindows = application.windowsMenu
        let oldHelp = application.helpMenu
        defer {
            application.mainMenu = oldMain
            application.servicesMenu = oldServices
            application.windowsMenu = oldWindows
            application.helpMenu = oldHelp
        }
        let menu = MainMenu.build()
        XCTAssertEqual(menu.items.map(\.title), ["KeeForge", "File", "Edit", "View", "Database", "Window", "Help"].map(localized))
        let command: NSEvent.ModifierFlags = .command
        let shift: NSEvent.ModifierFlags = [.command, .shift]
        let option: NSEvent.ModifierFlags = [.command, .option]
        let control: NSEvent.ModifierFlags = [.command, .control]
        let sortItems: [Item] = DatabaseViewModel.SortOrder.allCases.map { ($0.title, "", [], "chooseSortOrder:") }
        typealias Item = (String, String, NSEvent.ModifierFlags, String)
        var app: [Item] = [("About KeeForge", "", [], "showAboutPanel:")]
        #if KEEFORGE_DIRECT_DOWNLOAD
        app.append(("Check for Updates…", "", [], "checkForUpdates:"))
        #endif
        app += [
            ("Settings…", ",", command, "showSettings:"),
            ("Hide KeeForge", "h", command, "hide:"),
            ("Hide Others", "h", option, "hideOtherApplications:"),
            ("Show All", "", [], "unhideAllApplications:"),
            ("Quit KeeForge", "q", command, "terminate:"),
        ]
        let expected: [[Item]] = [app, [
            ("New Entry", "n", command, "newEntry:"),
            ("New Group", "n", shift, "newGroup:"),
            ("New Database…", "n", option, "newDatabase:"),
            ("Open Database File…", "o", command, "openDatabase:"),
            ("Connect to Server…", "", [], "connectToServer:"),
            ("Cloud Recovery", "", [], "showCloudRecovery:"),
            ("Close Window", "w", command, "performClose:"),
            ("Save", "s", command, "saveDatabase:"),
            ("Import Passwords…", "", [], "importPasswords:"),
            ("Merge from File…", "", [], "mergeFromFile:"),
            ("Export…", "", [], "exportDatabase:"),
            ("Export to Another App…", "", [], "exportToAnotherApp:"),
            ("Close Database", "w", shift, "closeDatabase:"),
        ], [
            ("Undo", "z", command, "undo:"), ("Redo", "z", shift, "redo:"),
            ("Cut", "x", command, "cut:"), ("Copy", "c", command, "copy:"),
            ("Paste", "v", command, "paste:"), ("Select All", "a", command, "selectAll:"),
            ("Copy Username", "b", shift, "copyUsername:"),
            ("Copy Password", "c", shift, "copyPassword:"),
            ("Copy URL", "u", shift, "copyURL:"),
            ("Copy Verification Code", "t", shift, "copyVerificationCode:"),
            ("Edit Entry", "e", command, "editEntry:"),
            ("Duplicate", "d", command, "duplicateSelectedEntry:"),
            ("Move to Group…", "", [], "moveSelectedEntries:"),
            ("Merge into Entry…", "", [], "mergeSelectedEntry:"),
            ("Delete", "\u{8}", command, "deleteSelection:"),
            ("Find", "f", command, "findEntry:"),
        ], [
            ("Hide Sidebar", "s", control, "toggleSidebar:"),
            (DatabaseCollection.allEntries.title, "1", command, "showAllEntries:"),
            (DatabaseCollection.verificationCodes.title, "2", command, "showVerificationCodes:"),
            (DatabaseCollection.passkeys.title, "3", command, "showPasskeys:"),
        ] + sortItems + [
            ("Ascending", "", [], "chooseSortDirection:"),
            ("Descending", "", [], "chooseSortDirection:"),
            ("Expand All Groups", MainMenu.rightArrowKey, control, "expandAllGroups:"),
            ("Collapse All Groups", MainMenu.leftArrowKey, control, "collapseAllGroups:"),
            ("Show in Large Type", "", [], "showInLargeType:"),
            ("Enter Full Screen", "f", control, "toggleFullScreen:"),
        ], [
            ("Lock", "l", command, "lockDatabase:"),
            ("Lock All Databases", "l", option, "lockAllDatabases:"),
            ("Sync Now", "r", shift, "syncNow:"),
            ("Discard Pending Upload…", "", [], "discardPendingUpload:"),
            ("Database Settings…", "i", command, "showDatabaseSettings:"),
            ("Change Master Key…", "", [], "changeMasterKey:"),
            ("Password Generator", "", [], "showPasswordGenerator:"),
        ], [
            ("Minimize", "m", command, "performMiniaturize:"),
            ("Zoom", "", [], "performZoom:"),
            ("Databases", "0", shift, "showDatabasesWindow:"),
            ("Bring All to Front", "", [], "arrangeInFront:"),
        ], [("KeeForge Help", "", [], "showHelp:"), ("Report a Bug", "", [], "reportBug:")]]
        let databaseActions: Set<String> = ["importPasswords:", "mergeFromFile:", "exportDatabase:", "exportToAnotherApp:", "newEntry:", "newGroup:", "saveDatabase:", "closeDatabase:", "copyUsername:", "copyPassword:", "copyURL:", "copyVerificationCode:", "editEntry:", "duplicateSelectedEntry:", "moveSelectedEntries:", "mergeSelectedEntry:", "deleteSelection:", "findEntry:", "showAllEntries:", "showVerificationCodes:", "showPasskeys:", "chooseSortOrder:", "chooseSortDirection:", "expandAllGroups:", "collapseAllGroups:", "showInLargeType:", "lockDatabase:", "syncNow:", "discardPendingUpload:", "showDatabaseSettings:", "changeMasterKey:"]
        let appActions: Set<String> = ["showAboutPanel:", "showSettings:", "newDatabase:", "openDatabase:", "showHelp:", "reportBug:", "checkForUpdates:", "showDatabasesWindow:", "connectToServer:", "showCloudRecovery:", "lockAllDatabases:", "showPasswordGenerator:"]
        for (top, contracts) in zip(menu.items, expected) {
            let submenu = try XCTUnwrap(top.submenu)
            let items = submenu.items.filter { $0.action != nil && $0.submenu == nil }
            XCTAssertEqual(items.map(\.title), contracts.map { localized($0.0) }, top.title)
            for (item, contract) in zip(items, contracts) {
                XCTAssertEqual(item.keyEquivalent, contract.1, item.title)
                XCTAssertEqual(item.keyEquivalentModifierMask, contract.2, item.title)
                XCTAssertEqual(item.action.map(NSStringFromSelector), contract.3, item.title)
                XCTAssertNil(item.target)
                let selector = NSSelectorFromString(contract.3)
                if databaseActions.contains(contract.3) {
                    XCTAssertTrue(DatabaseWindowController.instancesRespond(to: selector), contract.3)
                    XCTAssertFalse(AppDelegate.instancesRespond(to: selector), contract.3)
                } else if appActions.contains(contract.3) {
                    XCTAssertTrue(AppDelegate.instancesRespond(to: selector), contract.3)
                    XCTAssertFalse(DatabaseWindowController.instancesRespond(to: selector), contract.3)
                }
            }
        }
        XCTAssertEqual(separatedTitles(menu.items[1]), [
            ["New Entry", "New Group"], ["New Database…", "Open Database File…", "Connect to Server…", "Cloud Recovery"],
            ["Close Window", "Save"], ["Import Passwords…", "Merge from File…", "Export…", "Export to Another App…"], ["Close Database"],
        ].map { $0.map(localized) })
        XCTAssertEqual(separatedTitles(menu.items[2]).suffix(3), [
            ["Copy Username", "Copy Password", "Copy URL", "Copy Verification Code"],
            ["Edit Entry", "Duplicate", "Move to Group…", "Merge into Entry…", "Delete"], ["Find"],
        ].map { $0.map(localized) })
        XCTAssertEqual(separatedTitles(menu.items[3]), [
            [localized("Hide Sidebar")], [DatabaseCollection.allEntries.title, DatabaseCollection.verificationCodes.title,
             DatabaseCollection.passkeys.title],
            [localized("Sort By")] + DatabaseViewModel.SortOrder.allCases.map(\.title),
            ["Ascending", "Descending"].map(localized), ["Expand All Groups", "Collapse All Groups"].map(localized),
            [localized("Show in Large Type")], [localized("Enter Full Screen")],
        ])
        let sortHeader = try XCTUnwrap(menu.items[3].submenu?.items.first { $0.title == localized("Sort By") })
        XCTAssertTrue(sortHeader.isSectionHeader)
        XCTAssertEqual(separatedTitles(menu.items[4]), [["Lock", "Lock All Databases"], ["Sync Now", "Discard Pending Upload…"], ["Database Settings…", "Change Master Key…"], ["Password Generator"]].map { $0.map(localized) })
        let view = try XCTUnwrap(menu.items[3].submenu)
        XCTAssertEqual(view.items.filter { $0.action == #selector(DatabaseWindowController.chooseSortOrder) }
            .compactMap { $0.representedObject as? String }, DatabaseViewModel.SortOrder.allCases.map(\.rawValue))
        XCTAssertEqual(view.items.filter { $0.action == #selector(DatabaseWindowController.chooseSortDirection) }
            .compactMap { $0.representedObject as? Bool }, [true, false])
        MainMenu.install(menu)
        XCTAssertTrue(application.windowsMenu === menu.items[5].submenu)
        XCTAssertTrue(application.helpMenu === menu.items[6].submenu)
        XCTAssertEqual(application.servicesMenu?.title, localized("Services"))
    }

    func testLauncherWindowAndAppLevelCommandsIgnoreDatabaseState() throws {
        let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        // The host app's launch shows the Databases window when nothing else opens.
        let window = try XCTUnwrap(delegate.windowCoordinator.databasesWindow)
        XCTAssertEqual(window.identifier, DatabasesWindowController.identifier)
        XCTAssertEqual(window.contentMinSize, DatabasesWindowController.contentSize)
        let launcherWindow = try XCTUnwrap(window as? DatabasesWindow)
        let tallSheet = launcherWindow.frame(fitting: MacSheetMetrics.maxHeight)
        XCTAssertEqual(tallSheet.maxY, launcherWindow.frame.maxY, "Grows downward, keeping its top edge")
        XCTAssertGreaterThanOrEqual(tallSheet.height - (launcherWindow.frame.height - launcherWindow.contentLayoutRect.height),
                                    MacSheetMetrics.maxHeight, "A tallest sheet fits below the titlebar")
        XCTAssertEqual(launcherWindow.frame(fitting: 200), launcherWindow.frame, "A short sheet leaves the frame alone")
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        for selector in ["newDatabase:", "openDatabase:"] {
            XCTAssertTrue(delegate.validateMenuItem(item(selector)), selector)
        }
        XCTAssertEqual(delegate.validateMenuItem(item("connectToServer:")), delegate.windowCoordinator.launcher.canConnect)
        XCTAssertTrue(delegate.validateMenuItem(item("showCloudRecovery:")), "Recovery needs no database session")
        XCTAssertTrue(delegate.windowCoordinator.launcher.canConnect, "WebDAV and FTP are Mac servers")
        XCTAssertEqual(delegate.validateMenuItem(item("lockAllDatabases:")), delegate.windowCoordinator.canLockAllDatabases)
        XCTAssertEqual(delegate.validateMenuItem(item("showPasswordGenerator:")),
                       delegate.windowCoordinator.commandTarget()?.session.state == .unlocked,
                       "The generator follows the command-target database")
        XCTAssertTrue(NSApp.windowsMenu?.delegate is MacWindowMenuDecorator, "Database windows get lock glyphs")
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView), "The brand panel runs under the traffic lights")
        XCTAssertEqual(window.title, String(localized: "Databases"))
    }

    func testWindowMenuDecoratorMarksDatabaseWindowsByLockState() throws {
        let unlocked = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let locked = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let decorator = MacWindowMenuDecorator { window in
            window === unlocked ? true : window === locked ? false : nil
        }
        let menu = NSMenu()
        let items = [unlocked, locked, other].map { window -> NSMenuItem in
            let item = NSMenuItem(title: "", action: #selector(NSWindow.makeKeyAndOrderFront(_:)), keyEquivalent: "")
            item.target = window
            menu.addItem(item)
            return item
        }
        let plain = menu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        let plainImage = plain.image
        decorator.menuNeedsUpdate(menu)
        let open = try XCTUnwrap(items[0].image)
        let closed = try XCTUnwrap(items[1].image)
        XCTAssertEqual(open.tiffRepresentation,
                       NSImage(systemSymbolName: "lock.open.fill", accessibilityDescription: nil)?.tiffRepresentation)
        XCTAssertEqual(closed.tiffRepresentation,
                       NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?.tiffRepresentation)
        XCTAssertEqual(closed.accessibilityDescription, String(localized: "Locked"))
        XCTAssertNil(items[2].image, "Settings and other windows get no glyph")
        XCTAssertTrue(plain.image === plainImage, "Items that are not windows keep what AppKit gave them")
    }

    /// Row and sidebar menus target their controllers, which sit in the
    /// responder chain; a shared selector would catch the nil-targeted
    /// main-menu command first and validate it without a row.
    func testRowMenuSelectorsNeverShadowMainMenuCommands() throws {
        let mainSelectors = Set(Self.actions(in: MainMenu.build()))
        let session = DatabaseViewModel(databaseReference: try TestDatabaseSupport.makeReference(
            for: TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self))
        ))
        let presentation = MacWorkspacePresentation()
        let list = MacEntryListViewController(session: session, presentation: presentation, currentSession: { nil })
        let sidebar = MacSidebarViewController(session: session, presentation: presentation)
        let rowSelectors = ["copyRowUsername:", "copyRowPassword:", "duplicateEntry:", "restoreEntry:", "moveEntry:",
                            "deleteEntry:", "moveSelection:"]
        let groupSelectors = ["newSubgroup:", "editGroup:", "restoreGroup:", "moveGroup:", "deleteGroup:"]
        for name in rowSelectors { XCTAssertTrue(list.responds(to: NSSelectorFromString(name)), name) }
        for name in groupSelectors { XCTAssertTrue(sidebar.responds(to: NSSelectorFromString(name)), name) }
        let launcher = MacDatabasesLauncherViewController(launcher: MacDatabasesLauncherViewModel(references: { [] }))
        // Its deleteSelection: is Edit > Delete on purpose: the Databases window has no database window controller.
        let launcherSelectors = ["openClickedDatabase:", "performRowMenuItem:"]
        for name in launcherSelectors { XCTAssertTrue(launcher.responds(to: NSSelectorFromString(name)), name) }
        XCTAssertTrue(mainSelectors.isDisjoint(with: rowSelectors + groupSelectors + launcherSelectors),
                      "\(mainSelectors.intersection(rowSelectors + groupSelectors + launcherSelectors))")
        let appCommands = mainSelectors.map(NSSelectorFromString).filter {
            DatabaseWindowController.instancesRespond(to: $0) || AppDelegate.instancesRespond(to: $0)
        }
        for selector in appCommands where selector != #selector(NSSplitViewController.toggleSidebar(_:)) {
            let name = NSStringFromSelector(selector)
            XCTAssertFalse(list.responds(to: selector), "The entry list shadows \(name)")
            XCTAssertFalse(sidebar.responds(to: selector), "The sidebar shadows \(name)")
        }
    }

    private static func actions(in menu: NSMenu) -> [String] {
        menu.items.flatMap { item in
            (item.action.map { [NSStringFromSelector($0)] } ?? []) + (item.submenu.map(actions(in:)) ?? [])
        }
    }

    /// A menu's titles, split where its separators are.
    private func separatedTitles(_ top: NSMenuItem) -> [[String]] {
        var groups: [[String]] = [[]]
        for item in top.submenu?.items ?? [] {
            if item.isSeparatorItem { groups.append([]) } else { groups[groups.count - 1].append(item.title) }
        }
        return groups.filter { $0.isEmpty == false }
    }

    private func item(_ selector: String) -> NSMenuItem {
        NSMenuItem(title: "", action: NSSelectorFromString(selector), keyEquivalent: "")
    }

    private func localized(_ key: String) -> String { String(localized: String.LocalizationValue(key)) }
}
#endif
