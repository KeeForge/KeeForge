import AuthenticationServices
import SiteMatching
import XCTest
@testable import KeeForge

/// The bridge from service identifiers and entries to `SiteMatching`. The
/// matching rules themselves are tested in `Packages/SiteMatching`.
final class CredentialMatcherTests: XCTestCase {

    // MARK: - Conversions

    func testServiceIdentifiersBecomeRequests() throws {
        XCTAssertEqual(SiteRequest(ASCredentialServiceIdentifier(identifier: "github.com", type: .domain)), .domain("github.com"))
        XCTAssertEqual(SiteRequest(ASCredentialServiceIdentifier(identifier: "https://github.com/login", type: .URL)), .url("https://github.com/login"))
        let app = try makeAppIdentifier()
        XCTAssertEqual(SiteRequest(app), .app("A1B2C3D4E5.com.mybank.app"))
    }

    func testCandidateCarriesEveryURLField() {
        let entry = makeEntry(title: "Work", url: "https://example.com", customFields: [
            "KP2A_URL_1": "https://intranet.example.com",
            "KP2A_URL_2": "A1B2C3D4E5.com.example.app",
        ])
        let candidate = CredentialMatcher.candidate(entry)
        XCTAssertEqual(candidate.id, entry.id)
        XCTAssertEqual(Set(candidate.urls), ["https://example.com", "https://intranet.example.com", "A1B2C3D4E5.com.example.app"])
        XCTAssertEqual(candidate.urls.first, "https://example.com")
    }

    func testAProtectedExtraURLIsNeitherAWebURLNorACandidateURL() {
        var entry = makeEntry(title: "Work", url: "https://example.com", customFields: [
            "KP2A_URL_1": "https://secret.example.com",
            "KP2A_URL_2": "https://intranet.example.com",
        ])
        entry.protectedStringKeys = ["KP2A_URL_1"]
        XCTAssertEqual(entry.additionalURLs, ["https://intranet.example.com"])
        XCTAssertEqual(CredentialMatcher.webURLs(of: entry), ["https://example.com", "https://intranet.example.com"])
        XCTAssertEqual(CredentialMatcher.candidate(entry).urls, ["https://example.com", "https://intranet.example.com"])
    }

    func testWebURLsDropStoredAppIDs() {
        let entry = makeEntry(title: "MyBank", url: "A1B2C3D4E5.com.mybank.app", customFields: ["KP2A_URL_1": "https://mybank.app"])
        XCTAssertEqual(CredentialMatcher.webURLs(of: entry), ["https://mybank.app"])
    }

    func testMatchesMapBackToEntriesInOrder() {
        let parent = makeEntry(title: "Parent", url: "https://cvmd.com.ar")
        let sibling = makeEntry(title: "Sibling", url: "https://other.cvmd.com.ar")
        let exact = makeEntry(title: "Exact", url: "https://vt.cvmd.com.ar")
        let identifiers = ["vt.cvmd.com.ar", "cvmd.com.ar"].map { ASCredentialServiceIdentifier(identifier: $0, type: .domain) }

        XCTAssertEqual(CredentialMatcher.interactiveMatches(from: [parent, sibling, exact], for: identifiers).exact.map(\.id), [exact.id])
        let fallback = CredentialMatcher.interactiveMatches(from: [sibling, parent], for: identifiers)
        XCTAssertTrue(fallback.exact.isEmpty)
        XCTAssertEqual(fallback.possible.map(\.id), [parent.id, sibling.id])
        XCTAssertEqual(CredentialMatcher.strictMatchedEntries(from: [exact, parent, sibling], for: identifiers).map(\.id), [exact.id, parent.id, sibling.id])
        XCTAssertTrue(CredentialMatcher.hasWebHost(identifiers))
    }

    func testSiteRequestsMatchServiceIdentifiersForWebHosts() {
        let parent = makeEntry(title: "Parent", url: "https://example.com")
        let subdomain = makeEntry(title: "Subdomain", url: "https://login.example.com")
        let additional = makeEntry(title: "Additional", url: "https://example.net", customFields: [
            "KP2A_URL_1": "https://www.example.com/signin",
        ])
        let app = makeEntry(title: "App", url: "A1B2C3D4E5.com.mybank.app")
        let expired = makeEntry(title: "Expired", url: "https://example.com", expired: true)
        let entries = [subdomain, additional, app, parent, expired]
        let cases: [(host: String, exact: [UUID], possible: [UUID], strict: [UUID], listed: [UUID])] = [
            ("example.com", [additional.id, parent.id], [], [subdomain.id, additional.id, parent.id], [additional.id, parent.id, expired.id]),
            ("login.example.com", [subdomain.id], [], [subdomain.id], [subdomain.id]),
            ("accounts.example.com", [], [subdomain.id, additional.id, parent.id], [], []),
            ("example.net", [additional.id], [], [additional.id], [additional.id]),
            ("unrelated.org", [], [], [], []),
            ("mybank.app", [], [], [], []),
        ]

        for item in cases {
            let origin = "https://\(item.host)"
            let requests: [SiteRequest] = [.url(origin)]
            let matches = CredentialMatcher.interactiveMatches(from: entries, for: requests)
            let strict = CredentialMatcher.strictMatchedEntries(from: entries, for: requests).map(\.id)
            let listed = entries.filter { CredentialMatcher.listsRequestedSite($0, for: requests) }.map(\.id)
            XCTAssertEqual(matches.exact.map(\.id), item.exact, item.host)
            XCTAssertEqual(matches.possible.map(\.id), item.possible, item.host)
            XCTAssertEqual(strict, item.strict, item.host)
            XCTAssertEqual(listed, item.listed, item.host)

            for identifier in [
                ASCredentialServiceIdentifier(identifier: item.host, type: .domain),
                ASCredentialServiceIdentifier(identifier: origin, type: .URL),
            ] {
                let identifierMatches = CredentialMatcher.interactiveMatches(from: entries, for: [identifier])
                XCTAssertEqual(matches.exact.map(\.id), identifierMatches.exact.map(\.id), item.host)
                XCTAssertEqual(matches.possible.map(\.id), identifierMatches.possible.map(\.id), item.host)
                XCTAssertEqual(strict, CredentialMatcher.strictMatchedEntries(from: entries, for: [identifier]).map(\.id), item.host)
                XCTAssertEqual(listed, entries.filter { CredentialMatcher.listsRequestedSite($0, for: [identifier]) }.map(\.id), item.host)
            }
        }
    }

    func testSiteRequestRejectsSuggestionMovedToSubdomain() {
        let requests: [SiteRequest] = [.url("https://example.com")]
        var entry = makeEntry(title: "Example", url: "https://www.example.com/login")
        XCTAssertTrue(CredentialMatcher.listsRequestedSite(entry, for: requests))

        entry.url = "https://admin.example.com"
        XCTAssertEqual(CredentialMatcher.strictMatchedEntries(from: [entry], for: requests).map(\.id), [entry.id])
        XCTAssertFalse(CredentialMatcher.listsRequestedSite(entry, for: requests), "Issue 292: a stale suggestion requires its original host")

        entry.customFields["KP2A_URL_1"] = "https://example.com"
        XCTAssertTrue(CredentialMatcher.listsRequestedSite(entry, for: requests))
    }

    func testAppIdentifierHasNoWebHost() throws {
        let entries = [makeEntry(title: "Website", url: "https://mybank.app")]
        let app = try makeAppIdentifier()
        XCTAssertFalse(CredentialMatcher.hasWebHost([app]))
        XCTAssertTrue(CredentialMatcher.strictMatchedEntries(from: entries, for: [app]).isEmpty)
        XCTAssertTrue(CredentialMatcher.interactiveMatches(from: entries, for: [app]).possible.isEmpty)
    }

    func testAppSaveDraftDoesNotStrictlyMatchWebsiteOfSameSuffix() throws {
        let draft = AutoFillSaveCoordinator.initialDraft(
            for: try makeAppIdentifier(),
            username: "alex",
            password: "secret"
        )
        let saved = makeEntry(title: draft.title, url: draft.url)
        let website = [ASCredentialServiceIdentifier(identifier: "mybank.app", type: .domain)]

        XCTAssertTrue(CredentialMatcher.strictMatchedEntries(from: [saved], for: website).isEmpty)
        XCTAssertTrue(CredentialMatcher.interactiveMatches(from: [saved], for: website).possible.isEmpty)
    }

    // MARK: - Expiry

    func testExpiredEntriesNeverMatch() {
        let expired = makeEntry(title: "Expired", url: "https://vt.example.com", expired: true)
        let expiredSibling = makeEntry(title: "Expired sibling", url: "https://other.example.com", expired: true)
        let live = makeEntry(title: "Live", url: "https://mail.example.com")
        let request = [ASCredentialServiceIdentifier(identifier: "vt.example.com", type: .domain)]

        XCTAssertTrue(CredentialMatcher.strictMatchedEntries(from: [expired], for: request).isEmpty)
        let matches = CredentialMatcher.interactiveMatches(from: [expired, expiredSibling, live], for: request)
        XCTAssertTrue(matches.exact.isEmpty, "An expired exact match does not hide the fallback")
        XCTAssertEqual(matches.possible.map(\.id), [live.id])
    }

    func testExpandedSearchOffersHostlessEntriesWithoutRepeatingPossibleMatches() {
        let sibling = makeEntry(title: "Sibling", url: "https://other.cvmd.com.ar")
        let hostless = makeEntry(title: "No URL", url: "")
        let corpus = [sibling, hostless]
        let initial = AutoFillSearchResults(entries: [], searchIndex: EntrySearchIndex(entries: corpus), possibleEntries: [sibling], query: "", hasExpandedSearch: false)
        XCTAssertTrue(initial.entries.isEmpty)
        XCTAssertEqual(initial.possibleEntries.map(\.id), [sibling.id])
        XCTAssertTrue(initial.canShowAllEntries)

        let expanded = AutoFillSearchResults(entries: [], searchIndex: EntrySearchIndex(entries: corpus), possibleEntries: [sibling], query: "", hasExpandedSearch: true)
        XCTAssertEqual(expanded.entries.map(\.id), corpus.map(\.id))
        XCTAssertTrue(expanded.possibleEntries.isEmpty)
        XCTAssertFalse(expanded.canShowAllEntries)

        let searched = AutoFillSearchResults(entries: [], searchIndex: EntrySearchIndex(entries: corpus), possibleEntries: [sibling], query: "No URL", hasExpandedSearch: true)
        XCTAssertEqual(searched.entries.map(\.id), [hostless.id])
        XCTAssertTrue(searched.possibleEntries.isEmpty)
        XCTAssertTrue(searched.canShowAllEntries)
    }

    func testNoMatchesStillOffersExpansionAndSearchIncludesAdditionalURLs() {
        let entry = makeEntry(title: "Other", url: "https://unrelated.example",
                              customFields: ["KP2A_URL_1": "https://vt.cvmd.com.ar/login"])
        let empty = AutoFillSearchResults(entries: [], searchIndex: EntrySearchIndex(entries: [entry]), possibleEntries: [], query: "", hasExpandedSearch: false)
        XCTAssertTrue(empty.entries.isEmpty)
        XCTAssertTrue(empty.canShowAllEntries)
        let searched = AutoFillSearchResults(entries: [], searchIndex: EntrySearchIndex(entries: [entry]), possibleEntries: [], query: "vt.cvmd.com.ar", hasExpandedSearch: true)
        XCTAssertEqual(searched.entries.map(\.id), [entry.id])
    }

    #if os(macOS)
    func testAddWebsiteMenuItemNamesTheHostOnlyForEntriesWithoutIt() {
        let addition = AutoFillURLAddition(host: "login.example.com", url: "https://login.example.com") { _ in }
        let bank = makeEntry(title: "Bank", url: "https://bank.test")
        let stored = makeEntry(title: "Example Login", url: "https://login.example.com/signin")
        XCTAssertEqual(addition.menuTitle(for: bank), "Add login.example.com to This Entry")
        XCTAssertNil(addition.menuTitle(for: stored), "An entry that already stores the host offers no menu item")
    }

    func testMacDatabaseSwitcherIsTitledWithTheOpenDatabase() {
        let personal = DatabaseReference(id: UUID(), nickname: "Personal", filename: "personal.kdbx", isQuickLaunch: false, addedAt: .distantPast)
        let work = DatabaseReference(id: UUID(), nickname: nil, filename: "work.kdbx", isQuickLaunch: false, addedAt: .distantPast)
        let open = CredentialProviderDatabaseSwitcherContext(databases: [personal, work], currentDatabaseID: work.id) { _, _ in }
        XCTAssertEqual(open.currentDisplayName, "work")
        let unknown = CredentialProviderDatabaseSwitcherContext(databases: [personal], currentDatabaseID: nil) { _, _ in }
        XCTAssertNil(unknown.currentDisplayName)
    }
    #endif

    func testEmptyStateNamesTheRequestedSiteUntilTheUserSearches() {
        let requested = AutoFillEmptyStateCopy(searchText: "", initialSearchText: "", didEditSearch: false, requestHost: "shop.example.net")
        XCTAssertEqual(requested.requestedSite, "shop.example.net")
        XCTAssertEqual(requested.title, "Nothing for this site yet")
        XCTAssertFalse(requested.showsSearchMiss)

        let prefilled = AutoFillEmptyStateCopy(searchText: "example.net", initialSearchText: "example.net", didEditSearch: false, requestHost: "shop.example.net")
        XCTAssertEqual(prefilled.requestedSite, "example.net")

        let typed = AutoFillEmptyStateCopy(searchText: "bank", initialSearchText: "", didEditSearch: true, requestHost: "shop.example.net")
        XCTAssertNil(typed.requestedSite)
        XCTAssertEqual(typed.title, "No Credentials Found")
        XCTAssertTrue(typed.showsSearchMiss)

        let cleared = AutoFillEmptyStateCopy(searchText: "  ", initialSearchText: "", didEditSearch: true, requestHost: nil)
        XCTAssertEqual(cleared.title, "No Credentials Found")
        XCTAssertFalse(cleared.showsSearchMiss)
    }

    // MARK: - Helpers

    private func makeAppIdentifier() throws -> ASCredentialServiceIdentifier {
        guard #available(iOS 26.2, macOS 26.2, *) else {
            throw XCTSkip("App service identifiers require iOS 26.2 / macOS 26.2")
        }
        return ASCredentialServiceIdentifier(identifier: "A1B2C3D4E5.com.mybank.app", type: .app, displayName: "MyBank")
    }

    private func makeEntry(title: String, url: String, customFields: [String: String] = [:], expired: Bool = false) -> KPEntry {
        // A non-empty sentinel for hasPassword checks; nothing is decrypted here.
        KPEntry(
            title: title,
            username: "u",
            password: EncryptedValue(sealedData: Data([0]), hasValue: true),
            url: url,
            customFields: customFields,
            expires: expired,
            expiryTime: expired ? .distantPast : nil
        )
    }

    func testListsRequestedSiteIgnoresExpiry() {
        let expired = KPEntry(title: "Old", url: "https://github.com", expires: true, expiryTime: .distantPast)
        let github = [ASCredentialServiceIdentifier(identifier: "https://github.com", type: .URL)]
        XCTAssertTrue(CredentialMatcher.listsRequestedSite(expired, for: github))
        XCTAssertTrue(CredentialMatcher.strictMatchedEntries(from: [expired], for: github).isEmpty)
        XCTAssertFalse(CredentialMatcher.listsRequestedSite(
            expired, for: [ASCredentialServiceIdentifier(identifier: "gitlab.com", type: .domain)]
        ))
    }

    /// A strict match accepts a stored subdomain; a suggestion published for
    /// the parent host must not fill an entry that moved to that subdomain.
    func testListsRequestedSiteRequiresTheSuggestedHostItself() {
        let moved = KPEntry(title: "Admin", url: "https://admin.example.com")
        let parent = [ASCredentialServiceIdentifier(identifier: "example.com", type: .domain)]
        XCTAssertFalse(CredentialMatcher.strictMatchedEntries(from: [moved], for: parent).isEmpty)
        XCTAssertFalse(CredentialMatcher.listsRequestedSite(moved, for: parent))

        let www = KPEntry(title: "Example", url: "https://www.example.com/login")
        XCTAssertTrue(CredentialMatcher.listsRequestedSite(
            www, for: [ASCredentialServiceIdentifier(identifier: "https://example.com", type: .URL)]
        ))
    }
}
