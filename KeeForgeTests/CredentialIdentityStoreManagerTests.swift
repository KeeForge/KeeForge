import AuthenticationServices
import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class CredentialIdentityStoreManagerTests: XCTestCase {
    /// Owning-database id passed to the identity builders; every produced
    /// identity's record identifier is tagged with it (slice 02).
    private let someDatabaseID = UUID()
    private let sessionKey = SymmetricKey(size: .bits256)

    private static let testPEM = "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgZz8y\n-----END PRIVATE KEY-----"

    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
    }

    override func tearDown() async throws {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        try await super.tearDown()
    }

    // MARK: - passwordIdentities: basic identity creation

    func testIdentityWithUsernameAndURL() {
        let entry = makeEntry(title: "GitHub", url: "https://github.com", username: "octocat", hasPassword: true)
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities.first?.user, "octocat")
        XCTAssertEqual(identities.first?.serviceIdentifier.identifier, "https://github.com")
        XCTAssertEqual(identities.first?.serviceIdentifier.type, .URL)
    }

    func testIdentityRecordIdentifierIsTaggedDatabaseAndEntryEncoding() {
        let id = UUID()
        let entry = makeEntry(id: id, title: "Test", url: "https://example.com", username: "user", hasPassword: true)
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(
            identities.first?.recordIdentifier,
            CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: id).encoded
        )
    }

    func testRecordIdentifierHelperReadsPublishedIdentitySafely() {
        let entry = makeEntry(title: "Test", url: "https://example.com", username: "user", hasPassword: true)
        let identity = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)[0]

        XCTAssertEqual(
            CredentialIdentityStoreManager.recordIdentifier(of: identity),
            identity.recordIdentifier
        )
    }

    func testRecordIdentifierHelperSkipsRuntimeObjectsWithoutAccessor() {
        let identity = IdentityWithoutRecordIdentifier()

        XCTAssertNil(CredentialIdentityStoreManager.recordIdentifier(of: identity))
    }

    // MARK: - passwordIdentities: username fallback to title

    func testIdentityFallsBackToTitleWhenUsernameEmpty() {
        let entry = makeEntry(title: "Work Account", url: "https://example.com", username: "", hasPassword: true)
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities.first?.user, "Work Account")
    }

    // MARK: - passwordIdentities: entries that should be skipped

    func testIdentityEmptyWhenNoUsernameAndNoTitle() {
        let entry = makeEntry(title: "", url: "https://example.com", username: "", hasPassword: true)
        XCTAssertTrue(CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testIdentityEmptyWhenNoPassword() {
        let entry = makeEntry(title: "Test", url: "https://example.com", username: "user", hasPassword: false)
        XCTAssertTrue(CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testIdentityEmptyWhenURLEmpty() {
        let entry = makeEntry(title: "No URL", url: "", username: "user", hasPassword: true)
        XCTAssertTrue(CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testIdentityEmptyWhenURLWhitespace() {
        let entry = makeEntry(title: "Bad URL", url: "   ", username: "user", hasPassword: true)
        XCTAssertTrue(CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    /// An App ID stored as the URL before #137 is not a website to publish.
    func testIdentityEmptyWhenURLIsAStoredAppID() {
        let entry = makeEntry(title: "MyBank", url: "A1B2C3D4E5.com.mybank.app", username: "user", hasPassword: true)
        XCTAssertTrue(CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testStoredAppIDURLDoesNotSuppressAdditionalWebsiteIdentities() {
        let entry = makeEntry(
            title: "MyBank",
            url: "A1B2C3D4E5.com.mybank.app",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "https://login.mybank.com"]
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map(\.serviceIdentifier.identifier), ["https://login.mybank.com"])
    }

    // MARK: - passwordIdentities: multiple URLs (additionalURLs via KP2A_URL_*)

    func testMultipleIdentitiesForMultipleURLs() {
        let entry = makeEntry(
            title: "Multi",
            url: "https://github.com",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "https://gitlab.com"]
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)
        let domains = Set(identities.map { $0.serviceIdentifier.identifier })

        XCTAssertEqual(identities.count, 2)
        XCTAssertTrue(domains.contains("https://github.com"))
        XCTAssertTrue(domains.contains("https://gitlab.com"))
    }

    func testFallsBackToAdditionalURLWhenPrimaryInvalid() {
        let entry = makeEntry(
            title: "Fallback",
            url: "",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "https://backup.example.com"]
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities.first?.serviceIdentifier.identifier, "https://backup.example.com")
    }

    func testEmptyWhenAllURLsInvalid() {
        let entry = makeEntry(
            title: "No Valid URLs",
            url: "",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "", "KP2A_URL_2": ""]
        )
        XCTAssertTrue(CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    /// The host rules themselves are tested in `Packages/SiteMatching`.
    func testIdentitiesSkipHostsThatAreNotPublishable() {
        let entry = makeEntry(
            title: "Mixed",
            url: "https://192.168.1.1/admin",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "http://localhost:8080", "KP2A_URL_2": "https://co.uk", "KP2A_URL_3": "https://www.bbc.co.uk"]
        )
        XCTAssertEqual(
            CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID).map(\.serviceIdentifier.identifier),
            ["https://bbc.co.uk"]
        )
    }

    func testAdditionalURLsSkipsEmptyValues() {
        // KP2A_URL_1 is empty, KP2A_URL_2 has a valid domain — should use KP2A_URL_2
        let entry = makeEntry(
            title: "Sorted",
            url: "",
            username: "user",
            hasPassword: true,
            customFields: [
                "KP2A_URL_1": "",
                "KP2A_URL_2": "https://second.example.com",
            ]
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities.first?.serviceIdentifier.identifier, "https://second.example.com")
    }

    // MARK: - passwordIdentities: subdomains

    /// The system suggestion list shows the published identifier's host
    /// under the user name, so it has to tell sibling subdomains apart (#173).
    func testIdentityKeepsTheEntrySubdomain() {
        let wiki = makeEntry(title: "Wiki", url: "https://wiki.dept.example.com/login", username: "user", hasPassword: true)
        let mail = makeEntry(title: "Mail", url: "https://mail.example.com", username: "user", hasPassword: true)

        XCTAssertEqual(
            CredentialIdentityStoreManager.passwordIdentities(for: wiki, in: someDatabaseID).map(\.serviceIdentifier.identifier),
            ["https://wiki.dept.example.com"]
        )
        XCTAssertEqual(
            CredentialIdentityStoreManager.passwordIdentities(for: mail, in: someDatabaseID).map(\.serviceIdentifier.identifier),
            ["https://mail.example.com"]
        )
    }

    func testIdentitiesForSeveralSubdomainsOfOneEntryStaySeparate() {
        let entry = makeEntry(
            title: "Multi",
            url: "https://mail.example.com",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "https://wiki.example.com", "KP2A_URL_2": "https://mail.example.com/inbox"]
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map(\.serviceIdentifier.identifier), ["https://mail.example.com", "https://wiki.example.com"])
    }

    /// The identity store is outside the vault, so nothing but the host of
    /// an entry URL may reach it.
    func testIdentityCarriesOnlyTheHostOfTheEntryURL() {
        let entry = makeEntry(
            title: "Wiki",
            url: "http://account:secret@wiki.example.com:8443/login?token=abc#top",
            username: "user",
            hasPassword: true
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map(\.serviceIdentifier.identifier), ["https://wiki.example.com"])
    }

    /// The published host must be one the matcher accepts for the same
    /// entry, or a stale-identity fallback would find nothing to offer.
    func testPublishedSubdomainStrictlyMatchesItsOwnEntry() {
        let entry = makeEntry(title: "Wiki", url: "https://WWW.Wiki.Example.com:8443/login", username: "user", hasPassword: true)
        let sibling = makeEntry(title: "Mail", url: "https://mail.example.com", username: "user", hasPassword: true)
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map(\.serviceIdentifier.identifier), ["https://wiki.example.com"])
        XCTAssertEqual(
            CredentialMatcher.strictMatchedEntries(from: [entry, sibling], for: identities.map(\.serviceIdentifier)).map(\.id),
            [entry.id]
        )
    }

    func testIdentityForWWWAsRegistrableLabelMatchesOnlyItsOwnEntry() {
        let entry = makeEntry(title: "WWW", url: "https://www.co.uk/login", username: "user", hasPassword: true)
        let sameSuffix = makeEntry(title: "Bank", url: "https://bank.co.uk", username: "user", hasPassword: true)
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map(\.serviceIdentifier.identifier), ["https://www.co.uk"])
        XCTAssertEqual(
            CredentialMatcher.strictMatchedEntries(from: [entry, sameSuffix], for: identities.map(\.serviceIdentifier)).map(\.id),
            [entry.id]
        )
    }

    // MARK: - passwordIdentities: bare domain URLs

    func testIdentityWithBareDomainURL() {
        let entry = makeEntry(title: "Bare", url: "example.com", username: "user", hasPassword: true)
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities.first?.serviceIdentifier.identifier, "https://example.com")
    }

    // MARK: - passwordIdentities: deduplication

    func testDeduplicatesIdenticalDomains() {
        // Primary and additional URL resolve to same domain
        let entry = makeEntry(
            title: "Dup",
            url: "https://example.com",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "https://www.example.com"]
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities.first?.serviceIdentifier.identifier, "https://example.com")
    }

    // MARK: - oneTimeCodeIdentities (iOS 18+)

    func testOTCIdentityForEntryWithTOTP() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let id = UUID()
        let entry = makeEntry(
            id: id,
            title: "GitHub",
            url: "https://github.com",
            username: "octocat",
            hasPassword: false,
            hasTOTP: true
        )
        let identity = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).first

        XCTAssertNotNil(identity)
        XCTAssertEqual(identity?.label, "GitHub (octocat)")
        XCTAssertEqual(identity?.serviceIdentifier.identifier, "github.com")
        XCTAssertEqual(
            identity?.recordIdentifier,
            CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: id).encoded
        )
    }

    func testOTCIdentityEmptyWhenURLIsAStoredAppID() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "MyBank",
            url: "A1B2C3D4E5.com.mybank.app",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )

        XCTAssertTrue(CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testOTCIdentityUsesUsernameFallbackWhenTitleEmpty() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "",
            url: "https://example.com",
            username: "user@example.com",
            hasPassword: false,
            hasTOTP: true
        )
        let identity = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).first

        XCTAssertNotNil(identity)
        XCTAssertEqual(identity?.label, "user@example.com")
    }

    func testOTCIdentityUsesTitleAloneWhenUsernameAddsNothing() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let withoutUsername = makeEntry(title: "GitHub", url: "https://github.com", username: "", hasPassword: false, hasTOTP: true)
        let sameAsTitle = makeEntry(title: "octocat", url: "https://github.com", username: "octocat", hasPassword: false, hasTOTP: true)

        XCTAssertEqual(
            CredentialIdentityStoreManager.oneTimeCodeIdentities(for: withoutUsername, in: someDatabaseID).map(\.label),
            ["GitHub"]
        )
        XCTAssertEqual(
            CredentialIdentityStoreManager.oneTimeCodeIdentities(for: sameAsTitle, in: someDatabaseID).map(\.label),
            ["octocat"]
        )
    }

    /// Two accounts on one site share a title often enough that the title
    /// alone cannot tell their codes apart in the system list (#173).
    func testOTCIdentitiesForTwoAccountsOnOneSiteAreDistinguishable() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let admin = makeEntry(title: "Cloud", url: "https://cloud.example.com", username: "admin", hasPassword: false, hasTOTP: true)
        let user = makeEntry(title: "Cloud", url: "https://cloud.example.com", username: "member", hasPassword: false, hasTOTP: true)
        let labels = [admin, user].flatMap {
            CredentialIdentityStoreManager.oneTimeCodeIdentities(for: $0, in: someDatabaseID).map(\.label)
        }

        XCTAssertEqual(labels, ["Cloud (admin)", "Cloud (member)"])
    }

    func testOTCIdentityNilWhenNoTOTP() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "Test",
            url: "https://example.com",
            username: "user",
            hasPassword: true,
            hasTOTP: false
        )
        XCTAssertTrue(CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testOTCIdentityNilWhenNoURL() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "Test",
            url: "",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )
        XCTAssertTrue(CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testOTCIdentityNilWhenNoLabelOrUsername() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "",
            url: "https://example.com",
            username: "",
            hasPassword: false,
            hasTOTP: true
        )
        XCTAssertTrue(CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testOTCIdentityUsesAdditionalURLWhenPrimaryEmpty() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "Fallback OTC",
            url: "",
            username: "user",
            hasPassword: false,
            hasTOTP: true,
            customFields: ["KP2A_URL_1": "https://backup.example.com"]
        )
        let identity = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).first

        XCTAssertNotNil(identity)
        XCTAssertEqual(identity?.serviceIdentifier.identifier, "backup.example.com")
    }

    func testOTCIdentitiesPreserveExplicitSubdomain() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "VT",
            url: "https://vt.example.com/login",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )

        let identities = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map { $0.serviceIdentifier.identifier }, ["vt.example.com"])
    }

    func testOTCIdentitiesAcceptBareWebHost() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "Bare Host",
            url: "vt.example.com/login",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )

        let identities = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map { $0.serviceIdentifier.identifier }, ["vt.example.com"])
    }

    func testOTCIdentitiesUseDistinctExplicitWebHostsInURLOrder() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "Multiple",
            url: "https://vt.example.com/login",
            username: "user",
            hasPassword: false,
            hasTOTP: true,
            customFields: [
                "KP2A_URL_1": "https://example.com/otp",
                "KP2A_URL_2": "https://VT.EXAMPLE.COM/duplicate",
            ]
        )

        let identities = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map { $0.serviceIdentifier.identifier }, ["vt.example.com", "example.com"])
        XCTAssertEqual(Set(identities.map(\.recordIdentifier)).count, 1)
    }

    func testOTCIdentitiesSkipOtpauthAndNonWebURLs() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "URI Only",
            url: "otpauth://totp/example:user?secret=JBSWY3DPEHPK3PXP",
            username: "user",
            hasPassword: false,
            hasTOTP: true,
            customFields: ["KP2A_URL_1": "ftp://example.com/otp"]
        )

        XCTAssertTrue(CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).isEmpty)
    }

    func testOTCIdentitiesFoldWWWAndKeepExplicitPorts() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(
            title: "Normalized",
            url: "https://WWW.Example.com./login",
            username: "user",
            hasPassword: false,
            hasTOTP: true,
            customFields: [
                // A bare host:port parses with `example.com` as its scheme and
                // no host, so it only resolves via the `https://` retry.
                "KP2A_URL_1": "vt.example.com:8443/otp",
            ]
        )

        let identities = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.map { $0.serviceIdentifier.identifier }, ["example.com", "vt.example.com"])
    }

    func testOTCIdentityKeepsWWWWhenItIsTheRegistrableLabel() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let entry = makeEntry(title: "WWW", url: "https://www.co.uk/otp", username: "user", hasPassword: false, hasTOTP: true)

        XCTAssertEqual(
            CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).map { $0.serviceIdentifier.identifier },
            ["www.co.uk"]
        )
    }

    func testOTCIdentitiesSkipHostsWithoutARegistrableDomain() throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        for url in ["https://localhost:8080/otp", "https://192.168.1.1/otp"] {
            let entry = makeEntry(
                title: "Local",
                url: url,
                username: "user",
                hasPassword: false,
                hasTOTP: true
            )
            XCTAssertTrue(
                CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: someDatabaseID).isEmpty,
                "\(url) has no registrable domain and must not publish an OTC identity"
            )
        }
    }

    // MARK: - hasTOTP

    func testHasTOTPTrueWhenConfigPresent() {
        let entry = makeEntry(
            title: "TOTP Entry",
            url: "https://example.com",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )
        XCTAssertTrue(entry.hasTOTP)
    }

    func testHasTOTPFalseWhenNoConfig() {
        let entry = makeEntry(
            title: "No TOTP",
            url: "https://example.com",
            username: "user",
            hasPassword: true,
            hasTOTP: false
        )
        XCTAssertFalse(entry.hasTOTP)
    }

    // MARK: - Publication eligibility

    func testPopulatePublishesTOTPOnlyEntry() async throws {
        let entry = makeEntry(
            title: "TOTP Only",
            url: "https://example.com",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )
        let fake = installFake()
        CredentialIdentityStoreManager.populate(with: [entry], for: someDatabaseID)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        let identity = try XCTUnwrap(fake.stored.first as? ASOneTimeCodeCredentialIdentity)
        XCTAssertEqual(fake.stored.count, 1)
        XCTAssertEqual(identity.serviceIdentifier.identifier, "example.com")
        XCTAssertEqual(identity.label, "TOTP Only (user)")
        XCTAssertEqual(identity.recordIdentifier, "v2:\(someDatabaseID.uuidString):\(entry.id.uuidString)")
    }

    func testPopulateWithCredentiallessEntryClearsOwnStore() async {
        let entry = makeEntry(
            title: "Empty",
            url: "https://example.com",
            username: "user",
            hasPassword: false,
            hasTOTP: false
        )
        let fake = installFake()
        fake.stored = [seededPasswordIdentity(
            recordIdentifier: CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: entry.id).encoded
        )]
        CredentialIdentityStoreManager.populate(with: [entry], for: someDatabaseID)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testPopulateWithOnlyExpiredEntryClearsOwnStore() async {
        let entry = KPEntry(
            title: "Expired",
            username: "user",
            password: EncryptedValue(sealedData: Data([0]), hasValue: true),
            url: "https://example.com",
            expires: true,
            expiryTime: .distantPast
        )

        let fake = installFake()
        fake.stored = [seededPasswordIdentity(
            recordIdentifier: CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: entry.id).encoded
        )]
        CredentialIdentityStoreManager.populate(with: [entry], for: someDatabaseID)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    // MARK: - CredentialRecordIdentifier: wire format (slice 02)

    func testRecordIdentifierEncodedFormat() {
        let databaseID = UUID()
        let entryID = UUID()
        let identifier = CredentialRecordIdentifier(databaseID: databaseID, entryID: entryID)

        // The literal wire format — changing it must be a conscious act.
        XCTAssertEqual(identifier.encoded, "v2:\(databaseID.uuidString):\(entryID.uuidString)")
    }

    func testRecordIdentifierEncodeParseRoundTrip() {
        let identifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID())

        XCTAssertEqual(CredentialRecordIdentifier.parse(identifier.encoded), .current(identifier))
    }

    func testParseBareEntryUUIDClassifiesAsLegacy() {
        let entryID = UUID()

        XCTAssertEqual(CredentialRecordIdentifier.parse(entryID.uuidString), .legacy(entryID: entryID))
        // UUID(uuidString:) accepts lowercase, so lowercased pre-feature
        // identifiers resolve to the same entry.
        XCTAssertEqual(
            CredentialRecordIdentifier.parse(entryID.uuidString.lowercased()),
            .legacy(entryID: entryID)
        )
    }

    func testParseGarbageIsUnrecognized() {
        XCTAssertEqual(CredentialRecordIdentifier.parse("not-an-identifier"), .unrecognized)
        XCTAssertEqual(CredentialRecordIdentifier.parse(""), .unrecognized)
        XCTAssertEqual(CredentialRecordIdentifier.parse("::"), .unrecognized)
    }

    func testParseWrongVersionIsUnrecognized() {
        let databaseID = UUID().uuidString
        let entryID = UUID().uuidString

        XCTAssertEqual(CredentialRecordIdentifier.parse("v1:\(databaseID):\(entryID)"), .unrecognized)
        XCTAssertEqual(CredentialRecordIdentifier.parse("v3:\(databaseID):\(entryID)"), .unrecognized)
        // The version prefix is case-sensitive.
        XCTAssertEqual(CredentialRecordIdentifier.parse("V2:\(databaseID):\(entryID)"), .unrecognized)
    }

    func testParseTruncatedOrMalformedFieldsIsUnrecognized() {
        let databaseID = UUID().uuidString
        let entryID = UUID().uuidString

        XCTAssertEqual(CredentialRecordIdentifier.parse("v2:\(databaseID)"), .unrecognized)
        XCTAssertEqual(CredentialRecordIdentifier.parse("v2:\(databaseID):\(entryID):extra"), .unrecognized)
        XCTAssertEqual(CredentialRecordIdentifier.parse("v2:junk:\(entryID)"), .unrecognized)
        XCTAssertEqual(CredentialRecordIdentifier.parse("v2:\(databaseID):junk"), .unrecognized)
    }

    func testParseResultConveniences() {
        let identifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID())
        let current = CredentialRecordIdentifier.parse(identifier.encoded)
        XCTAssertEqual(current.entryID, identifier.entryID)
        XCTAssertEqual(current.databaseID, identifier.databaseID)

        let legacyEntryID = UUID()
        let legacy = CredentialRecordIdentifier.parse(legacyEntryID.uuidString)
        XCTAssertEqual(legacy.entryID, legacyEntryID)
        XCTAssertNil(legacy.databaseID, "Legacy identifiers carry no database attribution")

        let unrecognized = CredentialRecordIdentifier.parse("not-an-identifier")
        XCTAssertNil(unrecognized.entryID)
        XCTAssertNil(unrecognized.databaseID)
    }

    // MARK: - Identity tagging (slice 02)

    // Single-identity tagged-encoding equality is pinned by
    // testIdentityRecordIdentifierIsTaggedDatabaseAndEntryEncoding (password),
    // PasskeyTests.testPasskeyIdentityCreatedForPasskeyEntry (passkey), and
    // testOTCIdentityForEntryWithTOTP (one-time code) above.

    func testPasswordIdentitiesCarryTaggedRecordIdentifier() {
        // A multi-URL entry publishes several password identities that all
        // share one tagged record identifier — the property every removal
        // path (which keys on the identifier) relies on.
        let entry = makeEntry(
            title: "Multi",
            url: "https://github.com",
            username: "user",
            hasPassword: true,
            customFields: ["KP2A_URL_1": "https://gitlab.com"]
        )
        let identities = CredentialIdentityStoreManager.passwordIdentities(for: entry, in: someDatabaseID)

        XCTAssertEqual(identities.count, 2)
        for identity in identities {
            XCTAssertEqual(
                CredentialRecordIdentifier.parse(identity.recordIdentifier ?? ""),
                .current(CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: entry.id))
            )
        }
    }

    // MARK: - Manager operations against the fake store (slice 02)

    func testPopulateReplacesStoreWithTaggedIdentities() async {
        let fake = installFake()
        let databaseID = UUID()
        let first = makeEntry(title: "First", url: "https://first-site.com", username: "first", hasPassword: true)
        let second = makeEntry(title: "Second", url: "https://second-site.com", username: "second", hasPassword: true)

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.populate(with: [first, second], for: databaseID)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities"])
        XCTAssertEqual(
            Set(fake.stored.map { CredentialRecordIdentifier.parse($0.recordIdentifier ?? "") }),
            [
                .current(CredentialRecordIdentifier(databaseID: databaseID, entryID: first.id)),
                .current(CredentialRecordIdentifier(databaseID: databaseID, entryID: second.id)),
            ]
        )
    }

    func testPopulateFiltersExpiredEntries() async {
        let fake = installFake()
        let databaseID = UUID()
        let live = makeEntry(title: "Live", url: "https://live-site.com", username: "live", hasPassword: true)
        let expired = makeEntry(
            title: "Expired",
            url: "https://expired-site.com",
            username: "expired",
            hasPassword: true,
            expires: true,
            expiryTime: .distantPast
        )

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.populate(with: [live, expired], for: databaseID)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(
            storedRecordIdentifiers(fake),
            [CredentialRecordIdentifier(databaseID: databaseID, entryID: live.id).encoded]
        )
    }

    func testPopulateRefreshRemovesOldOTCDomainByRecordIdentifier() async throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let fake = installFake()
        let databaseID = UUID()
        let otherDatabaseID = UUID()
        let entry = makeEntry(
            title: "Subdomain",
            url: "https://vt.example.com/login",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )
        let oldEntry = makeEntry(
            id: entry.id,
            title: "Root",
            url: "https://example.com/login",
            username: "user",
            hasPassword: false,
            hasTOTP: true
        )
        fake.stored = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: oldEntry, in: databaseID)
            + CredentialIdentityStoreManager.passwordIdentities(
                for: makeEntry(title: "Other", url: "https://other.example", username: "other", hasPassword: true),
                in: otherDatabaseID
            )

        let mutation = expectMutations(2, on: fake)
        CredentialIdentityStoreManager.populate(with: [entry], for: databaseID)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities", "saveCredentialIdentities"])
        XCTAssertTrue(fake.stored.contains {
            ($0 as? ASOneTimeCodeCredentialIdentity)?.serviceIdentifier.identifier == "vt.example.com"
        })
        XCTAssertFalse(fake.stored.contains {
            ($0 as? ASOneTimeCodeCredentialIdentity)?.serviceIdentifier.identifier == "example.com"
        })
    }

    /// Identities published before #173 sit under the registrable domain; a
    /// refresh has to replace them, not leave both rows in the list.
    func testPopulateRefreshReplacesPasswordIdentityPublishedUnderRegistrableDomain() async {
        let fake = installFake()
        let databaseID = UUID()
        let otherDatabaseID = UUID()
        let entry = makeEntry(title: "Wiki", url: "https://wiki.example.com", username: "user", hasPassword: true)
        let earlierIdentity = ASPasswordCredentialIdentity(
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "example.com", type: .domain),
            user: "user",
            recordIdentifier: CredentialRecordIdentifier(databaseID: databaseID, entryID: entry.id).encoded
        )
        fake.stored = [earlierIdentity] + CredentialIdentityStoreManager.passwordIdentities(
            for: makeEntry(title: "Other", url: "https://other.example", username: "other", hasPassword: true),
            in: otherDatabaseID
        )

        let mutation = expectMutations(2, on: fake)
        CredentialIdentityStoreManager.populate(with: [entry], for: databaseID)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities", "saveCredentialIdentities"])
        XCTAssertEqual(
            Set(fake.stored.compactMap { ($0 as? ASPasswordCredentialIdentity)?.serviceIdentifier.identifier }),
            ["https://wiki.example.com", "https://other.example"]
        )
    }

    // MARK: - Site-matching rule changes

    /// Identities exist only for unlocked entries, so a site-matching rule
    /// change that alters them reaches the store at each database's next
    /// unlock, whose refresh must drop what the earlier rules published. Here
    /// those rules published `foo.1.2.3.4` and `www.1.1` (as `1.1`), which
    /// the URL Standard reads as IP addresses, and the host of an Android app
    /// URL (`Packages/SiteMatching`, H1, H6, P1).
    func testRefreshAfterASiteMatchingRuleChangeDropsIdentitiesTheEarlierRulesPublished() async throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        enum Shape: CaseIterable { case incremental, nonIncremental, unreadable }
        for shape in Shape.allCases {
            await resetCredentialIdentityStoreState()
            DatabaseListStore.clearAll()
            let fake = installFake()
            let databaseID = try registerDatabase(named: "rules.kdbx")
            let entry = makeEntry(
                title: "Router",
                url: "http://foo.1.2.3.4",
                username: "admin",
                hasPassword: true,
                hasTOTP: true,
                customFields: [
                    "KP2A_URL_1": "https://www.1.1",
                    "KP2A_URL_2": "https://login.example.com",
                    "KP2A_URL_3": "androidapp://com.mybank.app",
                ]
            )
            let recordIdentifier = CredentialRecordIdentifier(databaseID: databaseID, entryID: entry.id).encoded
            let earlierIdentities: [any ASCredentialIdentity] = [
                ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "https://foo.1.2.3.4", type: .URL),
                    user: "admin",
                    recordIdentifier: recordIdentifier
                ),
                ASPasswordCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "https://com.mybank.app", type: .URL),
                    user: "admin",
                    recordIdentifier: recordIdentifier
                ),
                ASOneTimeCodeCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "foo.1.2.3.4", type: .domain),
                    label: "Router (admin)",
                    recordIdentifier: recordIdentifier
                ),
                ASOneTimeCodeCredentialIdentity(
                    serviceIdentifier: ASCredentialServiceIdentifier(identifier: "1.1", type: .domain),
                    label: "Router (admin)",
                    recordIdentifier: recordIdentifier
                ),
            ]
            let otherDatabaseIdentities = CredentialIdentityStoreManager.passwordIdentities(
                for: makeEntry(title: "Other", url: "https://other.example", username: "other", hasPassword: true),
                in: UUID()
            )

            let mutations: Int
            switch shape {
            case .incremental:
                fake.stored = earlierIdentities + otherDatabaseIdentities
                mutations = 2
            case .nonIncremental:
                fake.supportsIncrementalUpdatesValue = false
                fake.stored = earlierIdentities
                mutations = 1
            case .unreadable:
                fake.stored = earlierIdentities
                fake.enumerationError = .nonConformingIdentities(count: earlierIdentities.count)
                mutations = 1
            }

            let refresh = expectMutations(mutations, on: fake, description: "Refresh for \(shape)")
            CredentialIdentityStoreManager.populate(with: [entry], for: databaseID)
            await fulfillment(of: [refresh], timeout: 1)

            let published = fake.stored
                .filter { $0.recordIdentifier == recordIdentifier }
                .map { identity -> String in
                    let kind = identity is ASOneTimeCodeCredentialIdentity ? "code" : "password"
                    return "\(kind) \(identity.serviceIdentifier.identifier)"
                }
            XCTAssertEqual(Set(published), ["password https://login.example.com", "code login.example.com"], "\(shape)")
            if shape == .incremental {
                XCTAssertEqual(fake.stored.count, published.count + otherDatabaseIdentities.count, "Other database kept")
            }
        }
    }

    func testPopulateWithNoEligibleEntriesEmptiesStore() async {
        let fake = installFake()

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.populate(with: [], for: UUID())
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testTargetedRemovalRemovesOnlyTargetDatabase() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let entryA1 = makeEntry(title: "A1", url: "https://a1-site.com", username: "a1", hasPassword: true)
        let entryA2 = makeEntry(title: "A2", url: "https://a2-site.com", username: "a2", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        let legacyIdentifier = UUID().uuidString
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA1, in: databaseA)
            + CredentialIdentityStoreManager.passwordIdentities(for: entryA2, in: databaseA)
            + CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)
            + [
                seededPasswordIdentity(recordIdentifier: legacyIdentifier),
                seededPasswordIdentity(recordIdentifier: "not-an-identifier", domain: "garbage-site.com"),
            ]

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities"])
        XCTAssertEqual(
            Set(storedRecordIdentifiers(fake)),
            [
                CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded,
                legacyIdentifier,
                "not-an-identifier",
            ]
        )
    }

    func testTargetedRemovalIncludingLegacySweepsLegacyIdentifiers() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)
            + CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)
            + [
                seededPasswordIdentity(recordIdentifier: UUID().uuidString),
                seededPasswordIdentity(recordIdentifier: "not-an-identifier", domain: "garbage-site.com"),
            ]

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseA, includingLegacyIdentifiers: true)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities"])
        XCTAssertEqual(
            Set(storedRecordIdentifiers(fake)),
            [
                CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded,
                "not-an-identifier",
            ]
        )
    }

    func testTargetedRemovalWithNothingMatchingIsNoOp() async {
        let fake = installFake()
        let databaseB = UUID()
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)
        fake.onMutation = { XCTFail("Nothing matches the target database; no removal call expected") }

        CredentialIdentityStoreManager.removeIdentities(forDatabase: UUID())
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(fake.stored.count, 1)
    }

    func testTargetedRemovalNeedsNoEntryData() async {
        // Pins "works with every database locked": the seeded identities are
        // hand-made from identifier strings alone — no KPEntry in sight.
        let fake = installFake()
        let databaseA = UUID()
        let targetIdentifier = CredentialRecordIdentifier(databaseID: databaseA, entryID: UUID()).encoded
        let otherIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        fake.stored = [
            seededPasswordIdentity(recordIdentifier: targetIdentifier),
            seededPasswordIdentity(recordIdentifier: otherIdentifier, domain: "other-site.com"),
        ]

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(storedRecordIdentifiers(fake), [otherIdentifier])
    }

    func testRemoveIdentitiesForEntriesRebuildsTaggedIdentities() async throws {
        let fake = installFake()
        let databaseA = UUID()
        let passwordEntry = makeEntry(title: "PW", url: "https://pw-site.com", username: "pw", hasPassword: true)
        let passkeyEntry = try makePasskeyEntry(domain: "pk-site.com")
        var published: [any ASCredentialIdentity] =
            CredentialIdentityStoreManager.passwordIdentities(for: passwordEntry, in: databaseA)
        published.append(
            try XCTUnwrap(CredentialIdentityStoreManager.passkeyIdentity(for: passkeyEntry, in: databaseA))
        )
        // The same entry published under another database's tag must survive:
        // the rebuilt record identifier includes the owning database.
        let foreignTwinIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: passwordEntry.id).encoded
        fake.stored = published + [
            seededPasswordIdentity(recordIdentifier: foreignTwinIdentifier, domain: "pw-site.com", user: "pw"),
        ]

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.removeIdentities(for: [passwordEntry, passkeyEntry], in: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities"])
        XCTAssertEqual(storedRecordIdentifiers(fake), [foreignTwinIdentifier])
        let removed = try XCTUnwrap(fake.removedIdentityBatches.first)
        XCTAssertEqual(removed.count, 2)
        let password = try XCTUnwrap(removed.compactMap { $0 as? ASPasswordCredentialIdentity }.first)
        XCTAssertEqual(password.serviceIdentifier.identifier, "https://pw-site.com")
        XCTAssertEqual(password.serviceIdentifier.type, .URL)
        XCTAssertEqual(password.user, "pw")
        XCTAssertEqual(password.recordIdentifier, "v2:\(databaseA.uuidString):\(passwordEntry.id.uuidString)")
        let passkey = try XCTUnwrap(removed.compactMap { $0 as? ASPasskeyCredentialIdentity }.first)
        XCTAssertEqual(passkey.relyingPartyIdentifier, "pk-site.com")
        XCTAssertEqual(passkey.userName, "alice@pk-site.com")
        XCTAssertEqual(passkey.credentialID, Data("test-credential-id".utf8))
        XCTAssertEqual(passkey.userHandle, Data("user-handle".utf8))
        XCTAssertEqual(passkey.recordIdentifier, "v2:\(databaseA.uuidString):\(passkeyEntry.id.uuidString)")
    }

    func testRemoveIdentitiesForEntriesAlsoRemovesOneTimeCodeIdentities() async throws {
        guard #available(iOS 18.0, macOS 15.0, *) else {
            throw XCTSkip("One-time code identities require iOS 18 / macOS 15")
        }

        let fake = installFake()
        let databaseA = UUID()
        // TOTP only, no password: the entry's whole footprint in the store is
        // its OTC identities, so nothing is removed unless they are rebuilt.
        let totpEntry = makeEntry(
            title: "TOTP Only",
            url: "https://vt.example.com/login",
            username: "user",
            hasPassword: false,
            hasTOTP: true,
            customFields: ["KP2A_URL_1": "https://example.com/otp"]
        )
        let survivor = makeEntry(title: "Other", url: "https://other-site.com", username: "o", hasPassword: true)
        let survivorIdentifier = CredentialRecordIdentifier(databaseID: databaseA, entryID: survivor.id).encoded
        let published = CredentialIdentityStoreManager.oneTimeCodeIdentities(for: totpEntry, in: databaseA)
        XCTAssertEqual(published.count, 2)
        fake.stored = published
            + CredentialIdentityStoreManager.passwordIdentities(for: survivor, in: databaseA)

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.removeIdentities(for: [totpEntry], in: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities"])
        XCTAssertEqual(storedRecordIdentifiers(fake), [survivorIdentifier])
        let removed = try XCTUnwrap(fake.removedIdentityBatches.first)
        XCTAssertEqual(removed.count, 2)
        XCTAssertEqual(
            removed.compactMap { ($0 as? ASOneTimeCodeCredentialIdentity)?.serviceIdentifier.identifier },
            ["vt.example.com", "example.com"]
        )
        for suppliedIdentity in removed {
            let identity = try XCTUnwrap(suppliedIdentity as? ASOneTimeCodeCredentialIdentity)
            XCTAssertEqual(identity.serviceIdentifier.type, .domain)
            XCTAssertEqual(identity.label, "TOTP Only (user)")
            XCTAssertEqual(identity.recordIdentifier, "v2:\(databaseA.uuidString):\(totpEntry.id.uuidString)")
        }
    }

    func testClearStoreEmptiesStore() async {
        let fake = installFake()
        fake.stored = [
            seededPasswordIdentity(
                recordIdentifier: CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: UUID()).encoded
            ),
        ]

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.clearStore()
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testDisabledStoreMakesEveryOperationANoOp() async {
        // System-settings-disabled edge: the OS already cleared the real
        // store, so every manager operation must gate on isEnabled().
        let fake = installFake()
        fake.isEnabledValue = false
        let seededIdentifier = CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: UUID()).encoded
        fake.stored = [seededPasswordIdentity(recordIdentifier: seededIdentifier)]
        fake.onMutation = { XCTFail("A disabled store must never be mutated") }
        let entry = makeEntry(title: "Disabled", url: "https://disabled-site.com", username: "user", hasPassword: true)

        CredentialIdentityStoreManager.populate(with: [entry], for: someDatabaseID)
        CredentialIdentityStoreManager.clearStore()
        CredentialIdentityStoreManager.removeIdentities(for: [entry], in: someDatabaseID)
        CredentialIdentityStoreManager.removeIdentities(forDatabase: someDatabaseID)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(storedRecordIdentifiers(fake), [seededIdentifier])
    }

    func testRemoveDatabaseObserverReceivesDatabaseID() async {
        _ = installFake() // keep the fire-and-forget Task off the real system store
        let databaseID = UUID()

        let defaultFlag = expectation(description: "Observer fires with the default legacy flag")
        CredentialIdentityStoreManager.removeDatabaseObserver = { observedID, includingLegacyIdentifiers in
            XCTAssertEqual(observedID, databaseID)
            XCTAssertFalse(includingLegacyIdentifiers, "The includingLegacyIdentifiers default is false")
            defaultFlag.fulfill()
        }
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseID)
        await fulfillment(of: [defaultFlag], timeout: 1)

        let sweepFlag = expectation(description: "Observer fires with includingLegacyIdentifiers")
        CredentialIdentityStoreManager.removeDatabaseObserver = { observedID, includingLegacyIdentifiers in
            XCTAssertEqual(observedID, databaseID)
            XCTAssertTrue(includingLegacyIdentifiers)
            sweepFlag.fulfill()
        }
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseID, includingLegacyIdentifiers: true)
        await fulfillment(of: [sweepFlag], timeout: 1)
    }

    // MARK: - Single-identity removal (slice 03)

    func testRemoveIdentityWithRecordIdentifierRemovesAllTypesForThatIdentifierOnly() async throws {
        let fake = installFake()
        let databaseID = UUID()
        let entryA = try makeFullCredentialEntry(domain: "a-site.com")
        let entryB = try makeFullCredentialEntry(domain: "b-site.com")
        let aIdentifier = CredentialRecordIdentifier(databaseID: databaseID, entryID: entryA.id).encoded
        let bIdentifier = CredentialRecordIdentifier(databaseID: databaseID, entryID: entryB.id).encoded
        let aIdentities = publishedIdentities(for: entryA, in: databaseID)
        let bIdentities = publishedIdentities(for: entryB, in: databaseID)
        // Password + passkey at minimum (+ OTC on iOS 18) — "all types"
        // must be more than a single identity for the test to mean anything.
        XCTAssertGreaterThanOrEqual(aIdentities.count, 2)
        fake.stored = aIdentities + bIdentities

        let mutation = expectMutations(1, on: fake)
        CredentialIdentityStoreManager.removeIdentity(withRecordIdentifier: aIdentifier)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities"])
        XCTAssertEqual(fake.stored.count, bIdentities.count)
        XCTAssertEqual(Set(storedRecordIdentifiers(fake)), [bIdentifier])
        let removed = try XCTUnwrap(fake.removedIdentityBatches.first)
        XCTAssertEqual(removed.count, aIdentities.count)
        XCTAssertEqual(removed.filter { $0 is ASPasswordCredentialIdentity }.count, 1)
        XCTAssertEqual(removed.filter { $0 is ASPasskeyCredentialIdentity }.count, 1)
        XCTAssertEqual(removed.filter { $0 is ASOneTimeCodeCredentialIdentity }.count, 1)
        let expectedRecordIdentifier = "v2:\(databaseID.uuidString):\(entryA.id.uuidString)"
        let password = try XCTUnwrap(removed.compactMap { $0 as? ASPasswordCredentialIdentity }.first)
        XCTAssertEqual(password.serviceIdentifier.identifier, "https://a-site.com")
        XCTAssertEqual(password.serviceIdentifier.type, .URL)
        XCTAssertEqual(password.user, "user@a-site.com")
        XCTAssertEqual(password.recordIdentifier, expectedRecordIdentifier)
        let passkey = try XCTUnwrap(removed.compactMap { $0 as? ASPasskeyCredentialIdentity }.first)
        XCTAssertEqual(passkey.relyingPartyIdentifier, "a-site.com")
        XCTAssertEqual(passkey.userName, "alice@a-site.com")
        XCTAssertEqual(passkey.credentialID, Data("test-credential-id".utf8))
        XCTAssertEqual(passkey.userHandle, Data("user-handle".utf8))
        XCTAssertEqual(passkey.recordIdentifier, expectedRecordIdentifier)
        let oneTimeCode = try XCTUnwrap(removed.compactMap { $0 as? ASOneTimeCodeCredentialIdentity }.first)
        XCTAssertEqual(oneTimeCode.serviceIdentifier.identifier, "a-site.com")
        XCTAssertEqual(oneTimeCode.serviceIdentifier.type, .domain)
        XCTAssertEqual(oneTimeCode.label, "Full a-site.com (user@a-site.com)")
        XCTAssertEqual(oneTimeCode.recordIdentifier, expectedRecordIdentifier)
    }

    func testRemoveIdentityWithRecordIdentifierNoMatchIsNoOp() async {
        let fake = installFake()
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: UUID())
        fake.onMutation = { XCTFail("An unknown identifier must not trigger a removal call") }

        CredentialIdentityStoreManager.removeIdentity(
            withRecordIdentifier: CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        )
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(fake.stored.count, 1)
    }

    func testRemoveIdentityWithRecordIdentifierNoOpWhenStoreDisabled() async {
        let fake = installFake()
        fake.isEnabledValue = false
        let targetIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        fake.stored = [seededPasswordIdentity(recordIdentifier: targetIdentifier)]
        fake.onMutation = { XCTFail("A disabled store must never be mutated") }

        CredentialIdentityStoreManager.removeIdentity(withRecordIdentifier: targetIdentifier)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(fake.stored.count, 1)
    }

    func testRemoveIdentityObserverReceivesExactIdentifierString() async {
        _ = installFake()
        let identifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded

        let observed = expectation(description: "removeIdentityObserver fires with the exact identifier")
        CredentialIdentityStoreManager.removeIdentityObserver = { observedIdentifier in
            XCTAssertEqual(observedIdentifier, identifier)
            observed.fulfill()
        }
        CredentialIdentityStoreManager.removeIdentity(withRecordIdentifier: identifier)
        await fulfillment(of: [observed], timeout: 1)
    }

    // MARK: - Per-database refresh decision tree (slice 04)

    func testRefreshOfTwoDatabasesYieldsUnion() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b-user", hasPassword: true)

        let firstRefresh = expectMutations(1, on: fake, description: "First refresh replaces the empty store")
        CredentialIdentityStoreManager.populate(with: [entryA], for: databaseA)
        await fulfillment(of: [firstRefresh], timeout: 1)

        let secondRefresh = expectMutations(1, on: fake, description: "Second refresh saves additively")
        CredentialIdentityStoreManager.populate(with: [entryB], for: databaseB)
        await fulfillment(of: [secondRefresh], timeout: 1)

        // The first refresh whole-replaces (no other publisher present); the
        // second detects A's tagged identities and goes additive — and since
        // B owns nothing stored yet, there is no removal call either.
        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities", "saveCredentialIdentities"])
        XCTAssertEqual(
            Set(storedRecordIdentifiers(fake)),
            [
                CredentialRecordIdentifier(databaseID: databaseA, entryID: entryA.id).encoded,
                CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded,
            ]
        )
    }

    func testRefreshUsesWholeStoreReplaceWhenNoOtherDatabasePresent() async {
        let fake = installFake()
        let databaseA = UUID()
        let entry1 = makeEntry(title: "One", url: "https://one-site.com", username: "one", hasPassword: true)
        let entry2 = makeEntry(title: "Two", url: "https://two-site.com", username: "two", hasPassword: true)

        // Empty store: whole replace.
        let firstRefresh = expectMutations(1, on: fake, description: "Refresh of the empty store")
        CredentialIdentityStoreManager.populate(with: [entry1], for: databaseA)
        await fulfillment(of: [firstRefresh], timeout: 1)
        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities"])

        // Store holding only this database's own (now stale) identities:
        // still a whole replace, never save, and the stale set is purged.
        let secondRefresh = expectMutations(1, on: fake, description: "Refresh over own stale identities")
        CredentialIdentityStoreManager.populate(with: [entry2], for: databaseA)
        await fulfillment(of: [secondRefresh], timeout: 1)

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities", "replaceCredentialIdentities"])
        XCTAssertEqual(
            storedRecordIdentifiers(fake),
            [CredentialRecordIdentifier(databaseID: databaseA, entryID: entry2.id).encoded]
        )
    }

    func testRefreshAfterEntryDeletionRemovesOnlyThatEntrysIdentities() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let entry1 = makeEntry(title: "E1", url: "https://e1-site.com", username: "e1", hasPassword: true)
        let entry2 = makeEntry(title: "E2", url: "https://e2-site.com", username: "e2", hasPassword: true)
        let entry3 = makeEntry(title: "E3", url: "https://e3-site.com", username: "e3", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entry1, in: databaseA)
            + CredentialIdentityStoreManager.passwordIdentities(for: entry2, in: databaseA)
            + CredentialIdentityStoreManager.passwordIdentities(for: entry3, in: databaseB)

        // entry2 was deleted from A; the refresh publishes only entry1.
        let mutation = expectMutations(2, on: fake, description: "Additive refresh removes then saves")
        CredentialIdentityStoreManager.populate(with: [entry1], for: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities", "saveCredentialIdentities"])
        XCTAssertEqual(
            Set(storedRecordIdentifiers(fake)),
            [
                CredentialRecordIdentifier(databaseID: databaseA, entryID: entry1.id).encoded,
                CredentialRecordIdentifier(databaseID: databaseB, entryID: entry3.id).encoded,
            ]
        )
    }

    func testRefreshPurgesLegacyIdentifiers() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        fake.stored = [seededPasswordIdentity(recordIdentifier: UUID().uuidString)]
            + CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)

        let mutation = expectMutations(2, on: fake, description: "Refresh removes the legacy identity and saves")
        CredentialIdentityStoreManager.populate(with: [entryA], for: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities", "saveCredentialIdentities"])
        XCTAssertEqual(
            Set(storedRecordIdentifiers(fake)),
            [
                CredentialRecordIdentifier(databaseID: databaseA, entryID: entryA.id).encoded,
                CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded,
            ]
        )
    }

    func testRefreshLeavesUnrecognizedIdentifiersInAdditiveMode() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        fake.stored = [seededPasswordIdentity(recordIdentifier: "not-an-identifier", domain: "garbage-site.com")]
            + CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)

        // A owns nothing stored and there is no legacy identity, so the
        // additive refresh saves without any removal call — and the garbage
        // identity survives (it dies only via whole replace or clearStore()).
        let mutation = expectMutations(1, on: fake, description: "Additive refresh saves only")
        CredentialIdentityStoreManager.populate(with: [entryA], for: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["saveCredentialIdentities"])
        XCTAssertEqual(
            Set(storedRecordIdentifiers(fake)),
            [
                "not-an-identifier",
                CredentialRecordIdentifier(databaseID: databaseA, entryID: entryA.id).encoded,
                CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded,
            ]
        )
    }

    func testRefreshPreservesEnumeratedIdentityWithoutRecordIdentifier() async {
        let fake = installFake()
        let databaseID = UUID()
        let unknownIdentity = IdentityWithoutRecordIdentifier()
        let entry = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)
        fake.stored = [unknownIdentity]

        let mutation = expectMutations(1, on: fake, description: "Conservative additive refresh")
        CredentialIdentityStoreManager.populate(with: [entry], for: databaseID)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["saveCredentialIdentities"])
        XCTAssertEqual(fake.stored.count, 2)
        XCTAssertTrue(fake.stored.contains {
            CredentialIdentityStoreManager.recordIdentifier(of: $0) == nil
        })
    }

    func testRefreshWithNoEligibleEntriesRemovesOwnAndLegacyOnlyWhenOthersPresent() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)
            + CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)
            + [seededPasswordIdentity(recordIdentifier: UUID().uuidString)]

        // An emptied database removes only its own + legacy identities;
        // removeAllCredentialIdentities must never run on the additive branch.
        let mutation = expectMutations(1, on: fake, description: "Removal-only refresh")
        CredentialIdentityStoreManager.populate(with: [], for: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeCredentialIdentities"])
        XCTAssertEqual(
            storedRecordIdentifiers(fake),
            [CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded]
        )
    }

    func testRefreshWithNoEligibleEntriesAndNoOthersEmptiesStore() async {
        let fake = installFake()
        let databaseA = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)

        let mutation = expectMutations(1, on: fake, description: "Whole-store clear")
        CredentialIdentityStoreManager.populate(with: [], for: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testRefreshSurvivesStoreClearedBetweenEnumerateAndMutate() async {
        let fake = installFake()
        let databaseA = UUID()
        let databaseB = UUID()
        let staleEntry = makeEntry(title: "Stale", url: "https://stale-site.com", username: "stale", hasPassword: true)
        let freshEntry = makeEntry(title: "Fresh", url: "https://fresh-site.com", username: "fresh", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: staleEntry, in: databaseA)
            + CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)
        // External clear right after the enumeration snapshot is taken: the
        // refresh decides "additive" on stale data (the accepted worst case).
        fake.onEnumerate = { fake.stored = [] }

        let mutation = expectMutations(2, on: fake, description: "Refresh completes against the cleared store")
        CredentialIdentityStoreManager.populate(with: [freshEntry], for: databaseA)
        await fulfillment(of: [mutation], timeout: 1)

        // The removal of A's stale subset acted on an already-empty store (a
        // no-op), the save still landed, and nothing crashed or threw. B's
        // externally cleared identities stay gone until B's next refresh.
        XCTAssertEqual(fake.calls, ["removeCredentialIdentities", "saveCredentialIdentities"])
        XCTAssertEqual(
            storedRecordIdentifiers(fake),
            [CredentialRecordIdentifier(databaseID: databaseA, entryID: freshEntry.id).encoded]
        )
    }

    func testDisabledStoreNoOpsRefresh() async {
        // Extends testDisabledStoreMakesEveryOperationANoOp to the additive
        // path: even with another database's identities seeded, a disabled
        // store is never enumerated into a mutation.
        let fake = installFake()
        fake.isEnabledValue = false
        let otherIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        fake.stored = [seededPasswordIdentity(recordIdentifier: otherIdentifier)]
        fake.onMutation = { XCTFail("Refresh must not touch a disabled store") }
        let entry = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)

        CredentialIdentityStoreManager.populate(with: [entry], for: UUID())
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(storedRecordIdentifiers(fake), [otherIdentifier])
    }

    func testConcurrentMutationsAreSerialized() async {
        let fake = installFake()
        fake.mutationDelayNanoseconds = 20_000_000
        let mutationCount = 8
        let mutationsFinished = expectation(description: "all queued mutations finish")
        mutationsFinished.expectedFulfillmentCount = mutationCount
        fake.onMutation = { mutationsFinished.fulfill() }

        for _ in 0..<mutationCount {
            CredentialIdentityStoreManager.clearStore()
        }

        await fulfillment(of: [mutationsFinished], timeout: 5)
        XCTAssertEqual(fake.maxConcurrentMutations, 1)
        XCTAssertEqual(fake.calls.count, mutationCount)
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testQueuedMutationCapturesStoreAtInvocation() async {
        let firstFake = installFake()
        firstFake.mutationDelayNanoseconds = 20_000_000

        CredentialIdentityStoreManager.clearStore()

        let secondFake = FakeCredentialIdentityStore()
        CredentialIdentityStoreManager.storeProviderOverride = secondFake
        CredentialIdentityStoreManager.clearStore()

        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertEqual(firstFake.calls, ["removeAllCredentialIdentities"])
        XCTAssertEqual(secondFake.calls, ["removeAllCredentialIdentities"])
    }

    func testPendingObserverCallbackDrainsAfterObserverReset() async {
        _ = installFake()
        let callbackObserved = expectation(description: "Captured observer callback runs before the queue barrier returns")
        var callbackCount = 0
        CredentialIdentityStoreManager.populateObserver = { _, _ in
            callbackCount += 1
            callbackObserved.fulfill()
        }

        CredentialIdentityStoreManager.populate(with: [], for: UUID())
        CredentialIdentityStoreManager.populateObserver = nil

        await CredentialIdentityStoreManager.waitForPendingMutations()
        await fulfillment(of: [callbackObserved], timeout: 1)
        XCTAssertEqual(callbackCount, 1)
    }

    func testMutationsPreserveSynchronousInvocationOrder() async {
        let fake = installFake()
        fake.mutationDelayNanoseconds = 20_000_000
        let databaseA = UUID()
        let databaseB = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b", hasPassword: true)
        let mutationsFinished = expectation(description: "ordered mutations finish")
        mutationsFinished.expectedFulfillmentCount = 3
        fake.onMutation = { mutationsFinished.fulfill() }

        CredentialIdentityStoreManager.populate(with: [entryA], for: databaseA)
        CredentialIdentityStoreManager.clearStore()
        CredentialIdentityStoreManager.populate(with: [entryB], for: databaseB)

        await fulfillment(of: [mutationsFinished], timeout: 5)
        XCTAssertEqual(
            fake.calls,
            ["replaceCredentialIdentities", "removeAllCredentialIdentities", "replaceCredentialIdentities"]
        )
        XCTAssertEqual(
            storedRecordIdentifiers(fake),
            [CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded]
        )
    }

    // MARK: - Stores without incremental updates (macOS)

    /// macOS reports `supportsIncrementalUpdates == false`, where Apple
    /// defines `saveCredentialIdentities` as "pass all credential identities"
    /// and `removeCredentialIdentities` as unsupported. Aggregation is
    /// therefore impossible: a refresh must be one whole-store replace, and
    /// the refreshed database becomes the only one the system suggests from.
    func testNonIncrementalStoreReplacesWholeStoreEvenWithAnotherDatabasePresent() async {
        let fake = installFake()
        fake.supportsIncrementalUpdatesValue = false
        fake.onEnumerate = { XCTFail("A non-incremental refresh must not enumerate the store") }

        let databaseA = UUID()
        let databaseB = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)

        let refresh = expectMutations(1, on: fake, description: "Whole-store replace")
        CredentialIdentityStoreManager.populate(with: [entryA], for: databaseA)
        await fulfillment(of: [refresh], timeout: 1)

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities"])
        XCTAssertEqual(
            storedRecordIdentifiers(fake),
            [CredentialRecordIdentifier(databaseID: databaseA, entryID: entryA.id).encoded]
        )
    }

    func testNonIncrementalRefreshWithNoEligibleEntriesClearsStore() async {
        let fake = installFake()
        fake.supportsIncrementalUpdatesValue = false

        let databaseA = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)

        let refresh = expectMutations(1, on: fake, description: "Clear")
        CredentialIdentityStoreManager.populate(with: [], for: databaseA)
        await fulfillment(of: [refresh], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testNonIncrementalTargetedDatabaseRemovalClearsStore() async {
        let fake = installFake()
        fake.supportsIncrementalUpdatesValue = false

        let databaseA = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)

        let removal = expectMutations(1, on: fake, description: "Clear in place of targeted removal")
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseA)
        await fulfillment(of: [removal], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testNonIncrementalSingleIdentityRemovalClearsStore() async {
        let fake = installFake()
        fake.supportsIncrementalUpdatesValue = false

        let databaseA = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)

        let removal = expectMutations(1, on: fake, description: "Clear in place of single-identity removal")
        CredentialIdentityStoreManager.removeIdentity(
            withRecordIdentifier: CredentialRecordIdentifier(databaseID: databaseA, entryID: entryA.id).encoded
        )
        await fulfillment(of: [removal], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testNonIncrementalStoreSkipsEverythingWhenProviderDisabled() async {
        let fake = installFake()
        fake.supportsIncrementalUpdatesValue = false
        fake.isEnabledValue = false
        fake.onMutation = { XCTFail("A disabled provider must not be mutated") }

        let databaseA = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)

        CredentialIdentityStoreManager.populate(with: [entryA], for: databaseA)
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseA)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertTrue(fake.calls.isEmpty)
    }

    // MARK: - System store enumeration sanitizing

    func testMalformedEnumerationFailsRatherThanReturningPartialStore() {
        let conforming = ASPasswordCredentialIdentity(
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: "example.com", type: .domain),
            user: "user",
            recordIdentifier: CredentialRecordIdentifier(databaseID: someDatabaseID, entryID: UUID()).encoded
        )
        // A lazily-bridged array whose deferred element check would trap on
        // the NSObject — the iOS 27.0 beta enumeration shape.
        let poisoned = NSArray(objects: conforming, NSObject()) as! [any ASCredentialIdentity]

        XCTAssertThrowsError(try SystemCredentialIdentityStore.validatedIdentities(poisoned)) { error in
            XCTAssertEqual(error as? CredentialIdentityStoreReadError, .nonConformingIdentities(count: 1))
        }
    }

    func testValidatedEnumerationPreservesFullyConformingArray() throws {
        let identities = CredentialIdentityStoreManager.passwordIdentities(
            for: makeEntry(title: "Site", url: "https://example.com", username: "user", hasPassword: true),
            in: someDatabaseID
        )
        XCTAssertFalse(identities.isEmpty)

        let sanitized = try SystemCredentialIdentityStore.validatedIdentities(identities)

        XCTAssertEqual(sanitized.count, identities.count)
        XCTAssertEqual(
            sanitized.compactMap(CredentialIdentityStoreManager.recordIdentifier(of:)),
            identities.compactMap(CredentialIdentityStoreManager.recordIdentifier(of:))
        )
    }

    func testMalformedEnumerationDoesNotBecomeAnEmptyStore() {
        let poisoned = NSArray(object: NSObject()) as! [any ASCredentialIdentity]
        XCTAssertThrowsError(try SystemCredentialIdentityStore.validatedIdentities(poisoned)) { error in
            XCTAssertEqual(error as? CredentialIdentityStoreReadError, .nonConformingIdentities(count: 1))
        }
    }

    func testValidatedEnumerationAcceptsAnEmptyStore() throws {
        XCTAssertTrue(try SystemCredentialIdentityStore.validatedIdentities([]).isEmpty)
    }

    // MARK: - Incremental stores that cannot be enumerated (iOS and macOS 27.0.1)

    /// With no other AutoFill-enabled database registered nothing else belongs
    /// in the store, so the refresh replaces it and stale identities go too.
    func testUnreadableEnumerationReplacesStoreForTheOnlyAutoFillDatabase() async throws {
        let fake = installFake()
        let database = try registerDatabase(named: "only.kdbx")
        let stale = makeEntry(title: "Stale", url: "https://stale-site.com", username: "stale", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: stale, in: database)
        fake.enumerationError = .nonConformingIdentities(count: 1)

        let current = makeEntry(title: "Current", url: "https://current-site.com", username: "current", hasPassword: true)
        let refresh = expectMutations(1, on: fake, description: "Whole-store replace")
        CredentialIdentityStoreManager.populate(with: [current], for: database)
        await fulfillment(of: [refresh], timeout: 1)

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities"])
        XCTAssertEqual(
            storedRecordIdentifiers(fake),
            [CredentialRecordIdentifier(databaseID: database, entryID: current.id).encoded]
        )
    }

    func testUnreadableEnumerationIgnoresDisabledDatabasesWhenChoosingReplace() async throws {
        let fake = installFake()
        let database = try registerDatabase(named: "enabled.kdbx")
        _ = try registerDatabase(named: "disabled.kdbx", autoFillEnabled: false)
        fake.enumerationError = .nonConformingIdentities(count: 1)

        let entry = makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)
        let refresh = expectMutations(1, on: fake, description: "Whole-store replace")
        CredentialIdentityStoreManager.populate(with: [entry], for: database)
        await fulfillment(of: [refresh], timeout: 1)

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities"])
    }

    func testUnreadableEnumerationClearsStoreWhenTheOnlyAutoFillDatabaseHasNoEligibleEntries() async throws {
        let fake = installFake()
        let database = try registerDatabase(named: "only.kdbx")
        let stale = makeEntry(title: "Stale", url: "https://stale-site.com", username: "stale", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: stale, in: database)
        fake.enumerationError = .nonConformingIdentities(count: 1)

        let refresh = expectMutations(1, on: fake, description: "Clear")
        CredentialIdentityStoreManager.populate(with: [], for: database)
        await fulfillment(of: [refresh], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    /// Another enabled database may own identities that cannot be seen, so
    /// the refresh must add to the store and never replace it.
    func testUnreadableEnumerationSavesAdditivelyWhenAnotherAutoFillDatabaseIsEnabled() async throws {
        let fake = installFake()
        let databaseA = try registerDatabase(named: "a.kdbx")
        let databaseB = try registerDatabase(named: "b.kdbx")
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)
        fake.enumerationError = .nonConformingIdentities(count: 1)

        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        let refresh = expectMutations(1, on: fake, description: "Additive save")
        CredentialIdentityStoreManager.populate(with: [entryA], for: databaseA)
        await CredentialIdentityStoreManager.waitForPendingMutations()
        await fulfillment(of: [refresh], timeout: 1)

        XCTAssertEqual(fake.calls, ["saveCredentialIdentities"])
        XCTAssertEqual(
            Set(storedRecordIdentifiers(fake)),
            [
                CredentialRecordIdentifier(databaseID: databaseA, entryID: entryA.id).encoded,
                CredentialRecordIdentifier(databaseID: databaseB, entryID: entryB.id).encoded,
            ]
        )
    }

    func testUnreadableEnumerationLeavesStoreAloneWhenAnotherDatabaseIsEnabledAndNothingIsEligible() async throws {
        let fake = installFake()
        let databaseA = try registerDatabase(named: "a.kdbx")
        let databaseB = try registerDatabase(named: "b.kdbx")
        let entryB = makeEntry(title: "B", url: "https://b-site.com", username: "b-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryB, in: databaseB)
        fake.enumerationError = .nonConformingIdentities(count: 1)
        fake.onMutation = { XCTFail("Another database's unseen identities must not be touched") }

        CredentialIdentityStoreManager.populate(with: [], for: databaseA)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(fake.stored.count, 1)
    }

    func testUnreadableEnumerationTargetedDatabaseRemovalClearsStore() async {
        let fake = installFake()
        let databaseA = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)
        fake.enumerationError = .nonConformingIdentities(count: 1)

        let removal = expectMutations(1, on: fake, description: "Clear in place of targeted removal")
        CredentialIdentityStoreManager.removeIdentities(forDatabase: databaseA)
        await fulfillment(of: [removal], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testUnreadableEnumerationSingleIdentityRemovalClearsStore() async {
        let fake = installFake()
        let databaseA = UUID()
        let entryA = makeEntry(title: "A", url: "https://a-site.com", username: "a-user", hasPassword: true)
        fake.stored = CredentialIdentityStoreManager.passwordIdentities(for: entryA, in: databaseA)
        fake.enumerationError = .nonConformingIdentities(count: 1)

        let removal = expectMutations(1, on: fake, description: "Clear in place of single-identity removal")
        CredentialIdentityStoreManager.removeIdentity(
            withRecordIdentifier: CredentialRecordIdentifier(databaseID: databaseA, entryID: entryA.id).encoded
        )
        await fulfillment(of: [removal], timeout: 1)

        XCTAssertEqual(fake.calls, ["removeAllCredentialIdentities"])
        XCTAssertTrue(fake.stored.isEmpty)
    }

    func testNonIncrementalRefreshDoesNotRequireEnumeration() async {
        let fake = installFake()
        fake.supportsIncrementalUpdatesValue = false
        fake.enumerationError = .nonConformingIdentities(count: 1)
        let entry = makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)
        CredentialIdentityStoreManager.populate(with: [entry], for: UUID())
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities"])
        XCTAssertEqual(fake.stored.count, 1)
    }

    // MARK: - Skipping an unchanged republish

    private enum StoreShape: CaseIterable { case incrementalReadable, wholeStore, unreadable }

    private func installFake(shape: StoreShape) -> FakeCredentialIdentityStore {
        let fake = installFake()
        switch shape {
        case .incrementalReadable: break
        case .wholeStore: fake.supportsIncrementalUpdatesValue = false
        case .unreadable: fake.enumerationError = .nonConformingIdentities(count: 1)
        }
        return fake
    }

    private func treeRoot(_ entries: [KPEntry]) -> KPGroup {
        KPGroup(name: "Root", groups: [KPGroup(name: "General", entries: entries)])
    }

    private func populateTree(_ root: KPGroup, for databaseID: UUID, skipping: Bool) {
        CredentialIdentityStoreManager.populate(
            fromTree: root,
            entries: { $0.autoFillEntries(excludingGroupID: $0.recycleBinUUID) },
            for: databaseID,
            skippingUnchangedPublication: skipping
        )
    }

    func testUnchangedTreeRefreshSkipsTheStoreInEveryShape() async throws {
        for shape in StoreShape.allCases {
            let fake = installFake(shape: shape)
            let database = try registerDatabase(named: "skip-\(shape).kdbx")
            let entry = makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)

            populateTree(treeRoot([entry]), for: database, skipping: false)
            await CredentialIdentityStoreManager.waitForPendingMutations()
            let callsAfterFirst = fake.calls
            XCTAssertEqual(callsAfterFirst.count, 1, "\(shape)")

            // A new tree object holding the same identities, e.g. a notes edit.
            var edited = entry
            edited.notes = "changed notes"
            populateTree(treeRoot([edited]), for: database, skipping: true)
            await CredentialIdentityStoreManager.waitForPendingMutations()
            XCTAssertEqual(fake.calls, callsAfterFirst, "An identical identity set must not be republished (\(shape))")
        }
    }

    func testChangedIdentitySetIsRepublishedInEveryShape() async throws {
        for shape in StoreShape.allCases {
            let fake = installFake(shape: shape)
            let database = try registerDatabase(named: "change-\(shape).kdbx")
            let entry = makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)
            populateTree(treeRoot([entry]), for: database, skipping: false)
            await CredentialIdentityStoreManager.waitForPendingMutations()
            let callCount = fake.calls.count

            var renamed = entry
            renamed.username = "someone-else"
            populateTree(treeRoot([renamed]), for: database, skipping: true)
            await CredentialIdentityStoreManager.waitForPendingMutations()
            XCTAssertGreaterThan(fake.calls.count, callCount, "\(shape)")
            // An unreadable store with other AutoFill databases saves additively
            // and cannot drop the old identity (documented); the new one is there.
            XCTAssertTrue(fake.stored.contains { ($0 as? ASPasswordCredentialIdentity)?.user == "someone-else" }, "\(shape)")
        }
    }

    /// Unlocks and explicit refreshes always write: the system can empty the
    /// store on its own (a provider switched off and on) without a trace.
    func testRefreshWithoutSkippingAlwaysWrites() async throws {
        let fake = installFake()
        let database = try registerDatabase(named: "forced.kdbx")
        let root = treeRoot([makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)])

        populateTree(root, for: database, skipping: false)
        populateTree(root, for: database, skipping: false)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities", "replaceCredentialIdentities"])
    }

    func testAnyOtherMutationInvalidatesTheRecordedPublication() async throws {
        let entry = makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)
        let recordIdentifier = CredentialRecordIdentifier(databaseID: UUID(), entryID: UUID()).encoded
        let interveningMutations: [(String, (UUID) -> Void)] = [
            ("clearStore", { _ in CredentialIdentityStoreManager.clearStore() }),
            ("removeIdentities(forDatabase:)", { CredentialIdentityStoreManager.removeIdentities(forDatabase: $0) }),
            ("removeIdentity(withRecordIdentifier:)", { _ in
                CredentialIdentityStoreManager.removeIdentity(withRecordIdentifier: recordIdentifier)
            }),
            ("removeIdentities(for:in:)", { CredentialIdentityStoreManager.removeIdentities(for: [entry], in: $0) }),
            ("populate for another database", { _ in
                CredentialIdentityStoreManager.populate(with: [], for: UUID())
            }),
        ]
        for (name, mutate) in interveningMutations {
            let fake = installFake()
            let database = try registerDatabase(named: "invalidate.kdbx")
            let root = treeRoot([entry])
            populateTree(root, for: database, skipping: false)
            mutate(database)
            await CredentialIdentityStoreManager.waitForPendingMutations()
            let callCount = fake.calls.count

            populateTree(root, for: database, skipping: true)
            await CredentialIdentityStoreManager.waitForPendingMutations()
            XCTAssertEqual(fake.calls.count, callCount + 1, "A refresh after \(name) must write again")
            XCTAssertFalse(fake.stored.isEmpty, name)
        }
    }

    /// The AutoFill extension stamps its own token after every write it makes,
    /// so a publication this process recorded earlier is stale.
    func testAMutationByAnotherProcessInvalidatesTheRecordedPublication() async throws {
        let fake = installFake()
        let database = try registerDatabase(named: "cross-process.kdbx")
        let root = treeRoot([makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)])
        populateTree(root, for: database, skipping: false)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        AppGroupContainer.defaults.set(UUID().uuidString, forKey: "credentialIdentityStoreMutationToken")
        populateTree(root, for: database, skipping: true)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities", "replaceCredentialIdentities"])
    }

    func testADisabledStoreOrAFailedWriteInvalidatesTheRecordedPublication() async throws {
        let fake = installFake()
        let database = try registerDatabase(named: "disabled-store.kdbx")
        let root = treeRoot([makeEntry(title: "Site", url: "https://site.example.com", username: "user", hasPassword: true)])
        populateTree(root, for: database, skipping: false)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        fake.isEnabledValue = false
        populateTree(root, for: database, skipping: true)
        await CredentialIdentityStoreManager.waitForPendingMutations()
        fake.isEnabledValue = true
        populateTree(root, for: database, skipping: true)
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertEqual(fake.calls, ["replaceCredentialIdentities", "replaceCredentialIdentities"])
    }

    func testTreePopulateAppliesTheEntrySelectorAndExpiryOffTheCaller() async throws {
        let fake = installFake()
        let database = try registerDatabase(named: "selector.kdbx")
        let live = makeEntry(title: "Live", url: "https://live-site.com", username: "live", hasPassword: true)
        let expired = makeEntry(
            title: "Expired", url: "https://expired-site.com", username: "expired", hasPassword: true,
            expires: true, expiryTime: .distantPast
        )
        let excluded = makeEntry(title: "Excluded", url: "https://excluded-site.com", username: "x", hasPassword: true)
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "General", entries: [live, expired]),
            KPGroup(name: "Hidden", entries: [excluded]),
        ])

        var observed: [UUID] = []
        CredentialIdentityStoreManager.populateObserver = { _, entries in observed = entries.map(\.id) }
        CredentialIdentityStoreManager.populate(
            fromTree: root,
            entries: { $0.groups[0].entries },
            for: database
        )
        await CredentialIdentityStoreManager.waitForPendingMutations()

        XCTAssertEqual(observed, [live.id])
        XCTAssertEqual(storedRecordIdentifiers(fake), [CredentialRecordIdentifier(databaseID: database, entryID: live.id).encoded])
    }

    // MARK: - Helpers

    private func makeEntry(
        id: UUID = UUID(),
        title: String,
        url: String,
        username: String,
        hasPassword: Bool,
        hasTOTP: Bool = false,
        customFields: [String: String] = [:],
        expires: Bool = false,
        expiryTime: Date? = nil
    ) -> KPEntry {
        let encrypted: EncryptedValue = hasPassword
            ? EncryptedValue(sealedData: Data([0]), hasValue: true)
            : .empty
        let totpConfig: TOTPConfig? = hasTOTP
            ? TOTPConfig(secret: EncryptedValue(sealedData: Data([0]), hasValue: true))
            : nil
        return KPEntry(
            id: id,
            title: title,
            username: username,
            password: encrypted,
            url: url,
            customFields: customFields,
            totpConfig: totpConfig,
            expires: expires,
            expiryTime: expiryTime
        )
    }

    private func makeSealedKey() throws -> EncryptedValue {
        try EncryptedValue.encrypt(Self.testPEM, using: sessionKey)
    }

    private func passkeyFields(domain: String) -> [String: String] {
        [
            PasskeyCredential.credentialIDKey: "dGVzdC1jcmVkZW50aWFsLWlk",
            PasskeyCredential.relyingPartyKey: domain,
            PasskeyCredential.usernameKey: "alice@\(domain)",
            PasskeyCredential.userHandleKey: "dXNlci1oYW5kbGU",
        ]
    }

    /// Entry carrying only a passkey credential (no password, no URL).
    private func makePasskeyEntry(id: UUID = UUID(), domain: String) throws -> KPEntry {
        KPEntry(
            id: id,
            title: "Passkey \(domain)",
            username: "",
            password: .empty,
            url: "",
            customFields: passkeyFields(domain: domain),
            passkeyPrivateKey: try makeSealedKey()
        )
    }

    /// Entry publishing every suggestion type: password, passkey, and (on
    /// iOS 18 / macOS 15) one-time code — all under one record identifier.
    private func makeFullCredentialEntry(id: UUID = UUID(), domain: String) throws -> KPEntry {
        KPEntry(
            id: id,
            title: "Full \(domain)",
            username: "user@\(domain)",
            password: EncryptedValue(sealedData: Data([0]), hasValue: true),
            url: "https://\(domain)",
            customFields: passkeyFields(domain: domain),
            passkeyPrivateKey: try makeSealedKey(),
            totpConfig: TOTPConfig(secret: EncryptedValue(sealedData: Data([0]), hasValue: true))
        )
    }

    /// Every identity `populate` would publish for `entry` (password +
    /// passkey, plus the one-time-code identities where available).
    private func publishedIdentities(for entry: KPEntry, in databaseID: UUID) -> [any ASCredentialIdentity] {
        var identities: [any ASCredentialIdentity] =
            CredentialIdentityStoreManager.passwordIdentities(for: entry, in: databaseID)
        if let passkey = CredentialIdentityStoreManager.passkeyIdentity(for: entry, in: databaseID) {
            identities.append(passkey)
        }
        if #available(iOS 18.0, macOS 15.0, *) {
            identities.append(
                contentsOf: CredentialIdentityStoreManager.oneTimeCodeIdentities(for: entry, in: databaseID)
            )
        }
        return identities
    }

    /// Hand-made identity for seeding the fake store with legacy, garbage,
    /// or foreign-database record identifiers (no KPEntry involved).
    private func seededPasswordIdentity(
        recordIdentifier: String?,
        domain: String = "seeded-site.com",
        user: String = "seeded-user"
    ) -> ASPasswordCredentialIdentity {
        ASPasswordCredentialIdentity(
            serviceIdentifier: ASCredentialServiceIdentifier(identifier: domain, type: .domain),
            user: user,
            recordIdentifier: recordIdentifier
        )
    }

    /// Adds a database to the registry the manager consults when the store
    /// cannot be enumerated, and returns its id.
    private func registerDatabase(named name: String, autoFillEnabled: Bool = true) throws -> UUID {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: url)
        let reference = try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: autoFillEnabled)
        DatabaseListStore.testUpsert(reference)
        return reference.id
    }

    private func storedRecordIdentifiers(_ fake: FakeCredentialIdentityStore) -> [String] {
        fake.stored.compactMap(\.recordIdentifier)
    }

    private func installFake() -> FakeCredentialIdentityStore {
        let fake = FakeCredentialIdentityStore()
        CredentialIdentityStoreManager.storeProviderOverride = fake
        return fake
    }

    /// Expectation fulfilled from the fake's `onMutation` hook exactly
    /// `count` times — the await point for the manager's fire-and-forget
    /// store operations (over-fulfillment fails the test).
    private func expectMutations(
        _ count: Int,
        on fake: FakeCredentialIdentityStore,
        description: String = "Store mutation"
    ) -> XCTestExpectation {
        let mutationExpectation = expectation(description: description)
        mutationExpectation.expectedFulfillmentCount = count
        fake.onMutation = { mutationExpectation.fulfill() }
        return mutationExpectation
    }
}

private final class IdentityWithoutRecordIdentifier: NSObject, ASCredentialIdentity {
    let serviceIdentifier = ASCredentialServiceIdentifier(identifier: "example.com", type: .domain)
    let user = "user"
    let recordIdentifier: String? = "not-used"
    var rank = 0

    override func responds(to selector: Selector!) -> Bool {
        if selector == Selector(("recordIdentifier")) {
            return false
        }
        return super.responds(to: selector)
    }
}
