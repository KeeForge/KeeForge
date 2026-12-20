#if os(macOS)
import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class MacEntryListModelTests: XCTestCase {
    private static let sortDefaultsKeys = ["KeeForge.sortOrder", "KeeForge.sortAscending"]
    private var savedSortDefaults: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        savedSortDefaults = Self.sortDefaultsKeys.reduce(into: [:]) { $0[$1] = UserDefaults.standard.object(forKey: $1) }
    }

    override func tearDown() async throws {
        for key in Self.sortDefaultsKeys {
            UserDefaults.standard.set(savedSortDefaults[key], forKey: key)
        }
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        try await super.tearDown()
    }

    // MARK: - Snapshot

    func testModePrecedenceIsSearchThenTagThenCollectionThenGroupThenRoot() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let workspace = session.workspace

        workspace.selectedGroupID = fixture.work.id
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .group(fixture.work.id))
        XCTAssertFalse(MacEntryListSnapshot.listIsEmpty(session: session))
        workspace.selectedCollection = .verificationCodes
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .collection(.verificationCodes))
        workspace.selectedTag = "Shared"
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .tag("Shared"))
        session.searchText = "zzz"
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .search("zzz"))
        session.searchText = ""
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .tag("Shared"))

        workspace.clearSelection()
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .group(try XCTUnwrap(session.workspaceRootGroupID)))
        workspace.selectedGroupID = UUID()
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .none)
        let none = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(none.rows, [])
        XCTAssertEqual(none.emptyState, .noGroupSelected)
        XCTAssertTrue(MacEntryListSnapshot.listIsEmpty(session: session))
    }

    func testRowsCarryIconsGlyphsAndRawFieldsWithoutSecrets() async throws {
        let iconID = UUID()
        let iconData = Data([1, 2, 3])
        let passkeyFields = [
            PasskeyCredential.credentialIDKey: "Y3JlZA",
            PasskeyCredential.relyingPartyKey: "example.com",
            PasskeyCredential.usernameKey: "alice",
            PasskeyCredential.userHandleKey: "aGFuZGxl",
        ]
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let rich = KPEntry(
            title: "Rich",
            username: "{REF:U@T:Plain}",
            url: "https://www.example.com/login",
            iconID: 12,
            customFields: passkeyFields,
            passkeyPrivateKey: EncryptedValue(sealedData: Data([0]), hasValue: true),
            totpConfig: Self.totp,
            creationTime: now.addingTimeInterval(-3),
            expires: true,
            expiryTime: now.addingTimeInterval(-1)
        )
        let custom = KPEntry(url: "https://custom.example", iconID: 3, customIconUUID: iconID,
                             creationTime: now.addingTimeInterval(-2), expires: true, expiryTime: now.addingTimeInterval(60))
        let plain = KPEntry(title: "Plain", username: "bob", iconID: 5, creationTime: now.addingTimeInterval(-1))
        let group = KPGroup(name: "Work", entries: [rich, custom, plain])
        let session = try await makeSession(
            root: KPGroup(name: "Root", groups: [group, KPGroup(name: "Home")]),
            customIcons: [iconID: iconData]
        )
        session.workspace.selectedGroupID = group.id
        session.sortOrder = .createdDate
        session.sortAscending = true

        let rows = MacEntryListSnapshot.make(session: session, showsWebsiteIcons: true, now: now).rows
        XCTAssertEqual(rows.map(\.id), [rich.id, custom.id, plain.id])
        XCTAssertEqual(rows.map(\.title), ["Rich", String(localized: "(untitled)"), "Plain"])
        XCTAssertEqual(rows.map(\.rawUsername), ["{REF:U@T:Plain}", "", "bob"])
        XCTAssertEqual(rows.map(\.icon), [.standard(12), .custom(iconData, standardIconID: 3), .standard(5)])
        XCTAssertEqual(rows.map(\.faviconDomain), ["www.example.com", nil, nil])
        XCTAssertEqual(rows.map(\.isExpired), [true, false, false])
        XCTAssertEqual(rows.map(\.hasPasskey), [true, false, false])
        XCTAssertEqual(rows.map(\.hasVerificationCode), [true, false, false])
        XCTAssertEqual(rows.map(\.isMovable), [true, true, true])

        let withoutFavicons = MacEntryListSnapshot.make(session: session, showsWebsiteIcons: false, now: now)
        XCTAssertEqual(withoutFavicons.rows.map(\.faviconDomain), [nil, nil, nil])
    }

    func testFolderPathOnlyWhenTheListSpansGroups() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let workspace = session.workspace

        workspace.selectedGroupID = fixture.work.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.folderPath), [nil, nil, nil])

        workspace.selectedCollection = .allEntries
        let collectionRows = MacEntryListSnapshot.make(session: session).rows
        XCTAssertEqual(Set(collectionRows.map(\.folderPath)), ["Root › Work", "Root › Home"])

        workspace.selectedTag = "Shared"
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.folderPath), ["Root › Work", "Root › Home"])

        session.searchText = "account"
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.folderPath),
                       ["Root › Work", "Root › Work", "Root › Work", "Root › Home"])
        XCTAssertEqual(session.folderPath(forEntryID: fixture.work.entries[0].id), "Work",
                       "The shared path iOS shows keeps its format")
    }

    func testFolderPathsStartAtTheGroupsRootAndNameEveryLevel() async throws {
        let deep = KPEntry(title: "Deep")
        let loose = KPEntry(title: "Loose")
        let development = KPGroup(name: "Development", entries: [deep])
        let work = KPGroup(name: "Work", groups: [development])
        let personal = KPGroup(name: "Personal", entries: [loose], groups: [work])
        let session = try await makeSession(root: KPGroup(name: "Wrapper", groups: [personal]))

        let paths = MacEntryListSnapshot.folderPaths(session: session)

        XCTAssertEqual(paths[deep.id], "Personal › Work › Development", "A one-child wrapper is skipped")
        XCTAssertEqual(paths[loose.id], "Personal", "An entry at the root shows the root's name")
        session.workspace.selectedCollection = .allEntries
        XCTAssertEqual(Set(MacEntryListSnapshot.make(session: session).rows.compactMap(\.folderPath)),
                       ["Personal", "Personal › Work › Development"])
    }

    func testSortFollowsSortOrderInEveryModeIncludingSearch() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        session.workspace.selectedGroupID = fixture.work.id

        session.sortOrder = .title
        session.sortAscending = true
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title),
                       ["Account A", "Account b", "Account c"])
        session.sortAscending = false
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title),
                       ["Account c", "Account b", "Account A"])
        session.sortOrder = .createdDate
        session.sortAscending = true
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title),
                       ["Account b", "Account A", "Account c"])

        session.sortOrder = .title
        session.workspace.selectedCollection = .verificationCodes
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title), ["Account A", "Home Account"])

        session.searchText = "account"
        let search = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(search.rows.map(\.title), ["Account A", "Account b", "Account c", "Home Account"])
        XCTAssertEqual(search.resultCount, 4)
        session.sortAscending = false
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title),
                       ["Home Account", "Account c", "Account b", "Account A"])
    }

    func testSearchListsAnEntryByItsAdditionalURL() async throws {
        let entry = KPEntry(title: "Router", customFields: ["KP2A_URL_1": "https://portal.example.net"])
        let protectedURL = KPEntry(
            title: "Hidden",
            customFields: ["KP2A_URL_1": "https://portal.example.org"],
            protectedStringKeys: ["KP2A_URL_1"]
        )
        let session = try await makeSession(root: KPGroup(name: "Root", entries: [entry, protectedURL]))

        session.searchText = "portal.example"

        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.id), [entry.id])
    }

    func testEmptyStatesCarryTodaysTexts() async throws {
        let emptyGroup = KPGroup(name: "Empty")
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [emptyGroup, KPGroup(name: "Other")]))
        let workspace = session.workspace

        workspace.selectedGroupID = emptyGroup.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noGroupEntries)
        workspace.selectedCollection = .allEntries
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noDatabaseEntries)
        workspace.selectedCollection = .verificationCodes
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noVerificationCodes)
        workspace.selectedCollection = .passkeys
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noPasskeys)
        workspace.selectedTag = "Gone"
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noTagEntries)
        session.searchText = "   "
        let prompt = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(prompt.emptyState, .searchPrompt)
        XCTAssertEqual(prompt.resultCount, 0)
        session.searchText = "nothing"
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noResults(query: "nothing"))

        session.searchText = ""
        let recycleBin = KPGroup(name: "Recycle Bin")
        session.draft = DatabaseDraft(
            rootGroup: KPGroup(name: "Root", groups: [emptyGroup.deepCopy(), recycleBin], recycleBinUUID: recycleBin.id),
            meta: KPMeta(recycleBin: .group(recycleBin.id)),
            sessionKey: try XCTUnwrap(session.sessionKey)
        )
        workspace.selectedGroupID = recycleBin.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .recycleBinEmpty)

        let expected: [(MacEntryListSnapshot.EmptyState, String, String, String, String?)] = [
            (.searchPrompt, String(localized: "Search Entries"),
             String(localized: "Type to search by title, username, URL, notes, or tags."), "magnifyingglass", nil),
            (.noResults(query: "x"), String(localized: "No Results"),
             String(localized: "No entries matched \"\("x")\"."), "magnifyingglass", "search.no-results"),
            (.noTagEntries, String(localized: "No Entries"),
             String(localized: "No entries carry this tag anymore."), "tray", nil),
            (.noVerificationCodes, String(localized: "No Verification Codes"),
             String(localized: "Entries with a verification code appear here."),
             DatabaseCollection.verificationCodes.systemImage, nil),
            (.noPasskeys, String(localized: "No Passkeys"),
             String(localized: "Passkeys saved through AutoFill appear here."), "person.badge.key", nil),
            (.noDatabaseEntries, String(localized: "No Entries"),
             String(localized: "This database has no entries."), "tray", nil),
            (.noGroupEntries, String(localized: "No Entries"),
             String(localized: "This group has no entries."), "tray", nil),
            (.recycleBinEmpty, String(localized: "Recycle Bin Is Empty"),
             String(localized: "Deleted entries and groups appear here."), "trash", nil),
            (.noGroupSelected, String(localized: "Select a Group"),
             String(localized: "Choose a group to view its entries."), "folder", nil),
        ]
        for (state, title, message, symbol, identifier) in expected {
            XCTAssertEqual(state.title, title)
            XCTAssertEqual(state.message, message)
            XCTAssertEqual(state.systemImage, symbol)
            XCTAssertEqual(state.accessibilityIdentifier, identifier)
        }
    }

    func testHeaderWordingFollowsTheBoardsPerModeWithPluralsAndSelection() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let workspace = session.workspace
        func header() -> MacEntryListSnapshot.Header? { MacEntryListSnapshot.make(session: session).header }
        let sep = MacEntryListSnapshot.headerSeparator
        let tagPrefix = String(localized: "Tag")
        XCTAssertEqual(session.databaseDisplayName, "Entry List")

        workspace.selectedGroupID = fixture.work.id
        XCTAssertEqual(header(), .init(title: "Work", isTag: false, subtitle: "Entry List\(sep)\(String(localized: "\(3) entries"))"))
        workspace.selectedGroupID = fixture.home.id
        XCTAssertEqual(header()?.subtitle, "Entry List\(sep)\(String(localized: "\(1) entries"))")
        workspace.selectedCollection = .allEntries
        XCTAssertEqual(header(), .init(title: DatabaseCollection.allEntries.title, isTag: false,
                                       subtitle: "Entry List\(sep)\(String(localized: "\(4) entries"))"))
        workspace.selectedCollection = .verificationCodes
        XCTAssertEqual(header()?.subtitle, "Entry List\(sep)\(String(localized: "\(2) entries"))")
        workspace.selectedCollection = .passkeys
        XCTAssertEqual(header(), .init(title: DatabaseCollection.passkeys.title, isTag: false,
                                       subtitle: "Entry List\(sep)\(String(localized: "\(0) entries"))"))
        workspace.selectedTag = "Shared"
        XCTAssertEqual(header(), .init(title: "Shared", isTag: true,
                                       subtitle: "\(tagPrefix)\(sep)\(String(localized: "\(2) entries in \(2) groups"))"))
        workspace.selectedTag = "Solo"
        XCTAssertEqual(header()?.subtitle, "\(tagPrefix)\(sep)\(String(localized: "\(0) entries"))")
        session.searchText = "account"
        XCTAssertEqual(header(), .init(title: String(localized: "Search"), isTag: false,
                                       subtitle: String(localized: "Results: \(4) · All of \("Entry List")")))
        session.searchText = ""

        workspace.selectedGroupID = fixture.work.id
        workspace.setEntrySelection([fixture.work.entries[0].id, fixture.work.entries[1].id, fixture.home.entries[0].id])
        XCTAssertEqual(header()?.subtitle, "Entry List\(sep)\(String(localized: "\(2) of \(3) selected"))",
                       "Only the picks this list shows")
        workspace.endEntrySelection()

        workspace.selectedGroupID = UUID()
        XCTAssertNil(header())
    }

    func testTagAndRecycleBinCountLinesUseTheirSingulars() async throws {
        let solo = KPEntry(title: "Solo", tags: ["One"])
        let gone = KPEntry(title: "Gone")
        let oldProjects = KPGroup(name: "Old Projects", entries: [KPEntry(title: "A"), KPEntry(title: "B")])
        let recycleBin = KPGroup(name: "Recycle Bin", entries: [gone], groups: [oldProjects])
        let work = KPGroup(name: "Work", entries: [solo])
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [work, recycleBin],
                                                          recycleBinUUID: recycleBin.id))
        let sep = MacEntryListSnapshot.headerSeparator
        session.workspace.selectedTag = "One"
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).header?.subtitle,
                       "\(String(localized: "Tag"))\(sep)\(String(localized: "\(1) entries in \(1) groups"))")
        session.workspace.selectedGroupID = recycleBin.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).header,
                       .init(title: String(localized: "Deleted Entries"), isTag: false,
                             subtitle: "\(String(localized: "Recycle Bin"))\(sep)\(String(localized: "\(1) entries"))"))
        session.workspace.selectedGroupID = oldProjects.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session, isSidebarCollapsed: true).header,
                       .init(title: "Old Projects", isTag: false,
                             subtitle: "\(String(localized: "Recycle Bin"))\(sep)\(String(localized: "\(2) entries"))"))
    }

    func testAHiddenSidebarPutsTheGroupsParentsInItsCountLine() async throws {
        let development = KPGroup(name: "Development", entries: [KPEntry(title: "GitHub")])
        let work = KPGroup(name: "Work", groups: [development])
        let root = KPGroup(name: "Personal", groups: [work, KPGroup(name: "Email")])
        let session = try await makeSession(root: root)
        let sep = MacEntryListSnapshot.headerSeparator
        func subtitle(_ collapsed: Bool) -> String? {
            MacEntryListSnapshot.make(session: session, isSidebarCollapsed: collapsed).header?.subtitle
        }

        session.workspace.selectedGroupID = development.id
        XCTAssertEqual(subtitle(false), "Entry List\(sep)\(String(localized: "\(1) entries"))")
        XCTAssertEqual(subtitle(true), "Personal › Work\(sep)\(String(localized: "\(1) entries"))")
        session.workspace.selectedGroupID = work.id
        XCTAssertEqual(subtitle(true), "Personal\(sep)\(String(localized: "\(0) entries"))", "Work's own entries")
        session.workspace.selectedGroupID = root.id
        XCTAssertEqual(subtitle(true), "Entry List\(sep)\(String(localized: "\(0) entries"))", "The root has no parents")
        session.workspace.selectedCollection = .allEntries
        XCTAssertEqual(subtitle(true), "Entry List\(sep)\(String(localized: "\(1) entries"))")
    }

    func testRowsFlagSSHKeysByAttachmentNameAndEmptyGroupsOfferNewEntry() async throws {
        let agent = KPEntry(title: "Staging Box", attachments: [
            KPAttachment(name: "id_ed25519", ref: 0), KPAttachment(name: "KeeAgent.settings", ref: 1),
        ])
        let keyOnly = KPEntry(title: "GitHub", attachments: [KPAttachment(name: "id_ed25519_ci", ref: 2)])
        let empty = KPGroup(name: "Empty")
        let binGroup = KPGroup(name: "Old")
        let recycleBin = KPGroup(name: "Recycle Bin", groups: [binGroup])
        let work = KPGroup(name: "Work", entries: [agent, keyOnly])
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [work, empty, recycleBin],
                                                          recycleBinUUID: recycleBin.id))

        session.workspace.selectedGroupID = work.id
        let snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: snapshot.rows.map { ($0.title, $0.hasSSHKey) }),
                       ["Staging Box": true, "GitHub": false], "Only KeeAgent's settings mark an SSH entry")
        XCTAssertFalse(snapshot.offersNewEntry, "A group with rows needs no button")

        session.workspace.selectedGroupID = empty.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noGroupEntries)
        XCTAssertTrue(MacEntryListSnapshot.make(session: session).offersNewEntry)
        session.workspace.selectedGroupID = binGroup.id
        XCTAssertFalse(MacEntryListSnapshot.make(session: session).offersNewEntry, "Not inside the recycle bin")
        session.workspace.selectedGroupID = recycleBin.id
        XCTAssertFalse(MacEntryListSnapshot.make(session: session).offersNewEntry)
        session.workspace.selectedCollection = .passkeys
        XCTAssertFalse(MacEntryListSnapshot.make(session: session).offersNewEntry, "Filters take no buttons")
    }

    func testFooterIsTheSelectionHintThenTheCodesOrSearchHintWhenThereAreRows() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let workspace = session.workspace
        func footer() -> MacEntryListSnapshot.Footer? { MacEntryListSnapshot.make(session: session).footer }

        workspace.selectedGroupID = fixture.work.id
        XCTAssertNil(footer())
        workspace.selectedCollection = .verificationCodes
        XCTAssertEqual(footer(), .verificationCodes)
        session.searchText = "account"
        XCTAssertEqual(footer(), .search)
        session.searchText = "nothing matches"
        XCTAssertNil(footer(), "No hint over an empty state")
        session.searchText = ""
        workspace.setEntrySelection([fixture.work.entries[0].id, fixture.work.entries[1].id])
        XCTAssertEqual(footer(), .multipleSelection)

        XCTAssertEqual(MacEntryListSnapshot.Footer.search.text,
                       String(localized: "Search covers titles, usernames, URLs, notes and tags in every group."))
        XCTAssertEqual(MacEntryListSnapshot.Footer.multipleSelection.text,
                       String(localized: "Command-click or Shift-click to select several entries."))
        XCTAssertEqual([MacEntryListSnapshot.Footer.verificationCodes, .search, .multipleSelection].map(\.accessibilityIdentifier),
                       ["verification-codes.hint", "search.hint", "entry-selection.hint"])
    }

    func testPasskeysListsLiveEntriesWithAPasskey() async throws {
        let passkeyFields = [
            PasskeyCredential.credentialIDKey: "Y3JlZA",
            PasskeyCredential.relyingPartyKey: "example.com",
            PasskeyCredential.usernameKey: "alice",
            PasskeyCredential.userHandleKey: "aGFuZGxl",
        ]
        func passkeyEntry(_ title: String) -> KPEntry {
            KPEntry(title: title, customFields: passkeyFields,
                    passkeyPrivateKey: EncryptedValue(sealedData: Data([0]), hasValue: true))
        }
        let recycleBin = KPGroup(name: "Recycle Bin", entries: [passkeyEntry("Recycled")])
        let work = KPGroup(name: "Work", entries: [passkeyEntry("GitHub"), KPEntry(title: "Plain")])
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [work, recycleBin],
                                                          recycleBinUUID: recycleBin.id))
        session.workspace.selectedCollection = .passkeys
        let snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(snapshot.rows.map(\.title), ["GitHub"])
        XCTAssertEqual(snapshot.rows.map(\.hasPasskey), [true], "The same detection as the row badge")
        XCTAssertEqual(snapshot.rows.map(\.folderPath), ["Root › Work"])
        XCTAssertEqual(session.collectionCounts.passkeys, 1)
        XCTAssertFalse(snapshot.showsVerificationCodes)
    }

    func testGroupsShowCodesOutsideTheRecycleBinWithoutTheCodesHint() async throws {
        let recycled = KPEntry(title: "Recycled", totpConfig: Self.totp)
        let inner = KPGroup(name: "Old", entries: [KPEntry(title: "Old Code", totpConfig: Self.totp)])
        let recycleBin = KPGroup(name: "Recycle Bin", entries: [recycled], groups: [inner])
        let work = KPGroup(name: "Work", entries: [KPEntry(title: "Code", totpConfig: Self.totp), KPEntry(title: "Plain")])
        let plain = KPGroup(name: "Plain", entries: [KPEntry(title: "No Code")])
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [work, plain, recycleBin],
                                                          recycleBinUUID: recycleBin.id))
        session.sortOrder = .title
        session.sortAscending = true

        session.workspace.selectedGroupID = work.id
        var snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertTrue(snapshot.showsVerificationCodes)
        XCTAssertTrue(snapshot.hasLiveVerificationCodes)
        XCTAssertEqual(snapshot.rows.map { snapshot.showsVerificationCode(on: $0) }, [true, false])
        XCTAssertNil(snapshot.footer, "The copy hint stays with Verification Codes")

        session.workspace.selectedGroupID = plain.id
        snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertFalse(snapshot.hasLiveVerificationCodes, "No code rows, nothing for the timer")

        for binGroupID in [recycleBin.id, inner.id] {
            session.workspace.selectedGroupID = binGroupID
            snapshot = MacEntryListSnapshot.make(session: session)
            XCTAssertFalse(snapshot.showsVerificationCodes, "The recycle bin and its groups show no codes")
            XCTAssertFalse(snapshot.rows.contains { snapshot.showsVerificationCode(on: $0) })
        }

        session.workspace.selectedCollection = .verificationCodes
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).footer, .verificationCodes)

        session.workspace.selectedGroupID = work.id
        session.lockRequest(force: true)
        XCTAssertFalse(MacEntryListSnapshot.make(session: session).showsVerificationCodes, "no session key, no codes")
    }

    func testSelectionSummaryNamesThePicksTheirSharedGroupAndItsActions() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let workspace = session.workspace
        XCTAssertNil(MacEntrySelectionSummary.make(session: session))

        workspace.setEntrySelection([fixture.work.entries[0].id, fixture.work.entries[1].id])
        let summary = try XCTUnwrap(MacEntrySelectionSummary.make(session: session))
        let sep = MacEntryListSnapshot.headerSeparator
        XCTAssertEqual(summary.title, String(localized: "\(2) Entries Selected"))
        XCTAssertEqual(summary.subtitle, "\(ListFormatter.localizedString(byJoining: ["Account A", "Account b"]))\(sep)Work")
        XCTAssertEqual(summary.iconEntryIDs, [fixture.work.entries[1].id, fixture.work.entries[0].id])
        XCTAssertTrue(summary.canMove)
        XCTAssertTrue(summary.canDelete)

        session.sortOrder = .databaseOrder
        let fileOrder = try XCTUnwrap(MacEntrySelectionSummary.make(session: session))
        XCTAssertEqual(fileOrder.subtitle, "\(ListFormatter.localizedString(byJoining: ["Account b", "Account A"]))\(sep)Work")
        XCTAssertEqual(fileOrder.iconEntryIDs, [fixture.work.entries[0].id, fixture.work.entries[1].id])
        session.sortOrder = .title

        let all = Set(fixture.work.entries.map(\.id) + fixture.home.entries.map(\.id))
        workspace.setEntrySelection(all)
        let spanning = try XCTUnwrap(MacEntrySelectionSummary.make(session: session))
        XCTAssertEqual(spanning.title, String(localized: "\(4) Entries Selected"))
        XCTAssertEqual(spanning.subtitle, ListFormatter.localizedString(byJoining: [
            "Account A", "Account b", "Account c", "Home Account",
        ]), "No path across groups")
        XCTAssertEqual(spanning.iconEntryIDs.count, MacEntrySelectionSummary.iconLimit)
    }

    func testIdentifiersAndCodeRowsPerMode() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let workspace = session.workspace

        workspace.selectedGroupID = fixture.work.id
        var snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(snapshot.rowIdentifier, "entry.navlink")
        XCTAssertNil(snapshot.containerIdentifier)
        XCTAssertTrue(snapshot.showsVerificationCodes, "A group's code rows show their code")
        XCTAssertEqual(snapshot.rows.map { snapshot.showsVerificationCode(on: $0) }, [true, false, false])
        XCTAssertNil(snapshot.resultCount)

        workspace.selectedCollection = .verificationCodes
        snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(snapshot.rowIdentifier, "entry.navlink")
        XCTAssertNil(snapshot.containerIdentifier)
        XCTAssertTrue(snapshot.showsVerificationCodes)

        workspace.selectedCollection = .allEntries
        XCTAssertFalse(MacEntryListSnapshot.make(session: session).showsVerificationCodes)

        workspace.selectedTag = "Shared"
        snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(snapshot.rowIdentifier, "search.entry.navlink")
        XCTAssertEqual(snapshot.containerIdentifier, "tag-entries.list")

        session.searchText = "account"
        snapshot = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(snapshot.rowIdentifier, "search.entry.navlink")
        XCTAssertEqual(snapshot.containerIdentifier, "search.results")
        session.searchText = "nothing"
        XCTAssertNil(MacEntryListSnapshot.make(session: session).containerIdentifier)
    }

    func testMovabilityFollowsTheRecycleBinAndReadOnly() async throws {
        let live = KPEntry(title: "Live")
        let recycled = KPEntry(title: "Recycled")
        let bin = KPGroup(name: "Recycle Bin", entries: [recycled])
        let work = KPGroup(name: "Work", entries: [live])
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [work, bin], recycleBinUUID: bin.id))
        session.workspace.selectedGroupID = bin.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.isMovable), [false])
        session.workspace.selectedGroupID = work.id
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.isMovable), [true])

        DatabaseListStore.testUpsert(session.databaseReference)
        session.setReadOnly(true)
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.isMovable), [false])
    }

    func testMakeDoesNotResolveFieldReferences() async throws {
        var entries = (0..<5_000).map { KPEntry(title: "Account \($0)", username: "user\($0)") }
        entries[4_999].username = "{REF:U@T:Account 0}"
        let group = KPGroup(name: "Accounts", entries: entries)
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [group, KPGroup(name: "Other")]))
        session.workspace.selectedGroupID = group.id
        XCTAssertFalse(try hasBuiltFieldReferenceCache(session))

        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.count, 5_000)
        session.workspace.selectedCollection = .allEntries
        _ = MacEntryListSnapshot.make(session: session)
        session.searchText = "account"
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.count, 5_000)

        XCTAssertFalse(try hasBuiltFieldReferenceCache(session), "make must leave usernames for the cell to resolve")
        XCTAssertEqual(session.resolvingFieldReferences(entries[4_999].username), "user0")
        XCTAssertTrue(try hasBuiltFieldReferenceCache(session), "probe must detect a built resolver")
    }

    // MARK: - Selection policy

    func testTableSelectionShowsTheVisibleBulkPicksOrTheSelectedEntry() {
        let rows = Self.rows(count: 3)
        let workspace = DatabaseWorkspaceState()
        XCTAssertEqual(MacEntryListSelection.tableSelection(rows: rows, workspace: workspace), [])
        workspace.selectedEntryID = rows[1].id
        XCTAssertEqual(MacEntryListSelection.tableSelection(rows: rows, workspace: workspace), [1])
        workspace.selectedEntryID = UUID()
        XCTAssertEqual(MacEntryListSelection.tableSelection(rows: rows, workspace: workspace), [])
        workspace.setEntrySelection([rows[0].id, rows[2].id, UUID()])
        XCTAssertEqual(MacEntryListSelection.tableSelection(rows: rows, workspace: workspace), [0, 2])
        workspace.setEntrySelection([])
        XCTAssertEqual(MacEntryListSelection.tableSelection(rows: rows, workspace: workspace), [])
    }

    func testApplyingTheTableSelectionMakesPicksOrOneSelectedEntry() {
        let rows = Self.rows(count: 3)
        let workspace = DatabaseWorkspaceState()

        MacEntryListSelection.apply(selectedIDs: [rows[0].id], to: workspace)
        XCTAssertNil(workspace.entrySelection)
        XCTAssertEqual(workspace.selectedEntryID, rows[0].id)

        MacEntryListSelection.apply(selectedIDs: [rows[0].id, rows[1].id], to: workspace)
        XCTAssertEqual(workspace.entrySelection, [rows[0].id, rows[1].id])

        workspace.setEntrySelection([UUID(), rows[0].id])
        MacEntryListSelection.apply(selectedIDs: [rows[2].id], to: workspace)
        XCTAssertNil(workspace.entrySelection, "the table's rows replace the picks")
        XCTAssertEqual(workspace.selectedEntryID, rows[2].id)

        MacEntryListSelection.apply(selectedIDs: [], to: workspace)
        XCTAssertNil(workspace.entrySelection)
        XCTAssertNil(workspace.selectedEntryID)
    }

    func testPicksAreDroppedWhenASearchOrSidebarChangeHidesThem() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let workspace = session.workspace
        let work = fixture.work.entries
        workspace.selectedCollection = .allEntries
        workspace.setEntrySelection([work[0].id, work[1].id, work[2].id])
        XCTAssertFalse(MacEntryListSelection.dropHiddenPicks(session: session), "every pick is on screen")

        session.searchText = "Account"
        XCTAssertFalse(MacEntryListSelection.dropHiddenPicks(session: session))
        session.searchText = "Account A"
        XCTAssertTrue(MacEntryListSelection.dropHiddenPicks(session: session))
        XCTAssertNil(workspace.entrySelection, "one pick left is the selected entry")
        XCTAssertEqual(workspace.selectedEntryID, work[1].id)

        session.searchText = ""
        workspace.selectedGroupID = fixture.work.id
        workspace.setEntrySelection([work[0].id, work[1].id])
        workspace.selectedGroupID = fixture.home.id
        XCTAssertTrue(MacEntryListSelection.dropHiddenPicks(session: session))
        XCTAssertNil(workspace.entrySelection)
        XCTAssertNil(workspace.selectedEntryID)

        workspace.selectedCollection = .allEntries
        workspace.setEntrySelection([work[0].id, work[1].id, fixture.home.entries[0].id])
        workspace.selectedCollection = .verificationCodes
        XCTAssertTrue(MacEntryListSelection.dropHiddenPicks(session: session))
        XCTAssertEqual(workspace.entrySelection, [work[1].id, fixture.home.entries[0].id])
        let header = try XCTUnwrap(MacEntryListSnapshot.make(session: session).header)
        XCTAssertTrue(header.subtitle.hasSuffix(String(localized: "\(2) of \(2) selected")))
        XCTAssertEqual(MacEntrySelectionSummary.make(session: session)?.title,
                       String(localized: "\(2) Entries Selected"))
    }

    func testAMergeThatMovesAPickOutOfTheGroupDropsIt() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let work = fixture.work.entries
        session.workspace.selectedGroupID = fixture.work.id
        session.workspace.setEntrySelection(Set(work.map(\.id)))

        let root = try XCTUnwrap(session.currentRootGroup).deepCopy()
        let workCopy = try XCTUnwrap(root.groups.first { $0.id == fixture.work.id })
        let moved = workCopy.entries.removeFirst()
        root.groups.first { $0.id == fixture.home.id }?.entries.append(moved)
        session.draft = DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: try XCTUnwrap(session.sessionKey))

        XCTAssertTrue(MacEntryListSelection.dropHiddenPicks(session: session))
        XCTAssertEqual(session.workspace.entrySelection, [work[1].id, work[2].id])
    }

    func testDeleteAndMoveActOnlyOnThePicksTheListShows() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let work = fixture.work.entries
        let presentation = MacWorkspacePresentation()
        let home = fixture.home.entries[0]
        session.workspace.selectedCollection = .allEntries
        session.workspace.setEntrySelection([work[0].id, home.id, work[2].id])
        // A sidebar change hides Home Account; no list view has pruned the picks yet.
        session.workspace.selectedGroupID = fixture.work.id

        presentation.beginSelectionDeletion(in: session)
        guard case .entries(let deleted) = presentation.pendingDeletion else {
            return XCTFail("Expected the picked entries' confirmation")
        }
        XCTAssertEqual(deleted, [work[0].id, work[2].id], "Delete never recycles a pick the list does not show")

        presentation.pendingDeletion = nil
        session.workspace.setEntrySelection([work[0].id, home.id, work[2].id])
        MacWorkspaceCommands(session: session, presentation: presentation).moveToGroup()
        guard case .entries(let moved) = presentation.pendingMove else {
            return XCTFail("Expected the picked entries' move")
        }
        XCTAssertEqual(moved, [work[0].id, work[2].id])
    }

    func testProposedSelectionFiltersImmovableRowsAndKeepsOneWhenReadOnly() {
        let rows = Self.rows(count: 4, immovable: [1, 3])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([1], current: [], rows: rows, isReadOnly: false), [1])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([], current: [0], rows: rows, isReadOnly: false), [])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([0, 1, 2, 3], current: [0], rows: rows, isReadOnly: false),
                       [0, 2])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([0, 1], current: [0], rows: rows, isReadOnly: false), [0])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([1, 3], current: [1], rows: rows, isReadOnly: false), [1],
                       "only immovable rows keep the current selection")

        XCTAssertEqual(MacEntryListSelection.proposedSelection([2], current: [0], rows: rows, isReadOnly: true), [2])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([0, 2], current: [0], rows: rows, isReadOnly: true), [0])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([0, 1, 2], current: [], rows: rows, isReadOnly: true), [])
        XCTAssertEqual(MacEntryListSelection.proposedSelection([1, 2], current: [0, 2], rows: rows, isReadOnly: true), [1])
    }

    // MARK: - Verification code clock

    func testClockShowsCodeAndCountdownAndCachesOnlyTheCurrentStep() async throws {
        let entry = KPEntry(title: "Code", totpConfig: Self.totp)
        let other = KPEntry(title: "Other")
        let group = KPGroup(name: "Work", entries: [entry, other])
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [group, KPGroup(name: "Home")]))
        var date = Date(timeIntervalSince1970: 1_000_000_005)
        var generated: [Date] = []
        let clock = MacVerificationCodeClock(now: { date }, generate: { _, _, at in
            generated.append(at)
            return generated.count.isMultiple(of: 2) ? "654321" : "123456"
        })

        XCTAssertEqual(clock.display(for: entry.id, session: session), MacVerificationCodeClock.Display(
            code: "123456", grouped: "123 456", secondsRemaining: 15, progress: 0.5
        ))
        XCTAssertEqual(clock.display(for: entry.id, session: session)?.isExpiring, false)
        date = date.addingTimeInterval(9)
        XCTAssertEqual(clock.display(for: entry.id, session: session)?.secondsRemaining, 6)
        XCTAssertEqual(clock.display(for: entry.id, session: session)?.isExpiring, false)
        date = date.addingTimeInterval(1)
        XCTAssertEqual(clock.display(for: entry.id, session: session)?.isExpiring, true, "the last five seconds")
        date = date.addingTimeInterval(4)
        XCTAssertEqual(clock.display(for: entry.id, session: session)?.code, "123456")
        XCTAssertEqual(clock.display(for: entry.id, session: session)?.secondsRemaining, 1)
        XCTAssertEqual(generated.count, 1, "the step's code is reused")
        XCTAssertEqual(clock.display(for: entry.id, session: session)?.isExpiring, true)

        date = date.addingTimeInterval(1)
        XCTAssertEqual(clock.display(for: entry.id, session: session), MacVerificationCodeClock.Display(
            code: "654321", grouped: "654 321", secondsRemaining: 30, progress: 1
        ))
        XCTAssertEqual(generated.count, 2)
        XCTAssertNil(clock.display(for: other.id, session: session))
        XCTAssertNil(clock.display(for: UUID(), session: session))
        XCTAssertEqual(clock.cachedCodeCount, 1)

        clock.forget(entry.id)
        XCTAssertEqual(clock.cachedCodeCount, 0, "a row scrolled away forgets its code")
        _ = clock.display(for: entry.id, session: session)
        XCTAssertEqual(generated.count, 3)

        clock.reset()
        XCTAssertEqual(clock.cachedCodeCount, 0)
        _ = clock.display(for: entry.id, session: session)
        XCTAssertEqual(generated.count, 4)

        let revision = session.contentRevision
        try session.deleteEntry(other.id, sendToRecycleBin: false)
        XCTAssertNotEqual(session.contentRevision, revision)
        _ = clock.display(for: entry.id, session: session)
        XCTAssertEqual(generated.count, 5, "a content change drops the cache")

        session.lockRequest(force: true)
        XCTAssertNil(clock.display(for: entry.id, session: session))
        XCTAssertEqual(clock.cachedCodeCount, 0, "lock clears the cache")
        XCTAssertEqual(generated.count, 5)
        session.workspace.selectedCollection = .verificationCodes
        XCTAssertFalse(MacEntryListSnapshot.make(session: session).showsVerificationCodes, "no session key, no codes")
    }

    func testClockDefaultsToTheRealGenerator() async throws {
        let session = try await makeSession(root: KPGroup(name: "Root"))
        let config = TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: try XCTUnwrap(session.sessionKey)))
        let entry = KPEntry(title: "Real", totpConfig: config)
        let group = KPGroup(name: "Work", entries: [entry])
        session.draft = DatabaseDraft(
            rootGroup: KPGroup(name: "Root", groups: [group, KPGroup(name: "Home")]),
            meta: KPMeta(),
            sessionKey: try XCTUnwrap(session.sessionKey)
        )
        let date = Date(timeIntervalSince1970: 59)
        let display = try XCTUnwrap(MacVerificationCodeClock(now: { date }).display(for: entry.id, session: session))
        XCTAssertEqual(display.code, TOTPGenerator.generateCode(config: config, sessionKey: try XCTUnwrap(session.sessionKey), date: date))
        XCTAssertNotEqual(display.code, TOTPGenerator.placeholderCode)
        XCTAssertEqual(display.secondsRemaining, 1)
    }

    // MARK: - Helpers

    private static let totp = TOTPConfig(secret: EncryptedValue(sealedData: Data([0]), hasValue: true))

    private struct Fixture {
        let session: DatabaseViewModel
        let work: KPGroup
        let home: KPGroup
    }

    /// Work holds three accounts in tree order b, A, c (created in that
    /// order); Home holds one. Two carry codes and the "Shared" tag.
    private func makeFixture() async throws -> Fixture {
        func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
        let work = KPGroup(name: "Work", entries: [
            KPEntry(title: "Account b", tags: ["Shared"], creationTime: date(1)),
            KPEntry(title: "Account A", totpConfig: Self.totp, creationTime: date(2)),
            KPEntry(title: "Account c", creationTime: date(3)),
        ])
        let home = KPGroup(name: "Home", entries: [
            KPEntry(title: "Home Account", tags: ["Shared"], totpConfig: Self.totp, creationTime: date(4)),
        ])
        let session = try await makeSession(root: KPGroup(name: "Root", groups: [work, home]))
        session.sortOrder = .title
        session.sortAscending = true
        return Fixture(session: session, work: work, home: home)
    }

    private func makeSession(
        root: KPGroup,
        customIcons: [UUID: Data] = [:]
    ) async throws -> DatabaseViewModel {
        let created = try await DatabaseCreationService.create(
            request: DatabaseCreationRequest(
                displayName: "Entry List",
                destination: .appOnlyAcknowledged,
                password: "entry list password"
            )
        )
        let session = DatabaseViewModel(createdDatabase: created)
        session.draft = DatabaseDraft(
            rootGroup: root,
            meta: KPMeta(recycleBin: root.recycleBinUUID.map { .group($0) }, customIcons: customIcons),
            sessionKey: try XCTUnwrap(session.sessionKey)
        )
        return session
    }

    private static func rows(count: Int, immovable: Set<Int> = []) -> [MacEntryListSnapshot.Row] {
        (0..<count).map { index in
            MacEntryListSnapshot.Row(
                id: UUID(), title: "Row \(index)", rawUsername: "", isUsernameProtected: false, folderPath: nil,
                icon: .standard(0),
                faviconDomain: nil, isExpired: false, hasPasskey: false, hasVerificationCode: false,
                hasSSHKey: false, isMovable: immovable.contains(index) == false
            )
        }
    }

    private func hasBuiltFieldReferenceCache(_ viewModel: DatabaseViewModel) throws -> Bool {
        let cache = try XCTUnwrap(
            Mirror(reflecting: viewModel).children.first { $0.label == "fieldReferenceResolver" },
            "Resolver storage was renamed; update this probe."
        )
        return Mirror(reflecting: cache.value).children.isEmpty == false
    }
}
#endif
