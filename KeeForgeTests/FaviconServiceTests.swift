import XCTest
@testable import KeeForge

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

final class FaviconServiceTests: XCTestCase {
    private let showWebsiteIconsKey = "KeeForge.showWebsiteIcons"

    private var sharedDefaults: UserDefaults {
        AppGroupContainer.defaults
    }

    private var cacheOverrideRoot: URL!

    override func setUp() {
        super.setUp()
        cacheOverrideRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FaviconServiceTests-\(UUID().uuidString)", isDirectory: true)
        FaviconService.cacheContainerURLOverride = cacheOverrideRoot
    }

    override func tearDown() {
        sharedDefaults.removeObject(forKey: showWebsiteIconsKey)
        FaviconService.clearCache()
        FaviconService.cacheContainerURLOverride = nil
        if let cacheOverrideRoot {
            try? FileManager.default.removeItem(at: cacheOverrideRoot)
        }
        super.tearDown()
    }

    // MARK: - Domain Extraction

    func testAProtectedURLHasNoFaviconDomain() {
        let open = KPEntry(title: "Mail", url: "https://mail.example.com/inbox")
        XCTAssertEqual(open.faviconDomain, "mail.example.com")
        let shielded = KPEntry(title: "Mail", url: "https://mail.example.com/inbox", protectedStringKeys: ["URL"])
        XCTAssertNil(shielded.faviconDomain, "a protected URL's host is never sent to the icon service")
    }

    func testExtractDomainFromHTTPS() {
        XCTAssertEqual(FaviconService.extractDomain(from: "https://www.google.com/search?q=test"), "www.google.com")
    }

    func testExtractDomainFromHTTP() {
        XCTAssertEqual(FaviconService.extractDomain(from: "http://example.org/path"), "example.org")
    }

    func testExtractDomainWithoutScheme() {
        XCTAssertEqual(FaviconService.extractDomain(from: "github.com/user/repo"), "github.com")
    }

    func testExtractDomainLowercased() {
        XCTAssertEqual(FaviconService.extractDomain(from: "https://GitHub.COM"), "github.com")
    }

    func testExtractDomainFromEmptyString() {
        XCTAssertNil(FaviconService.extractDomain(from: ""))
    }

    func testExtractDomainFromWhitespace() {
        XCTAssertNil(FaviconService.extractDomain(from: "   "))
    }

    func testExtractDomainRejectsLocalhost() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://localhost:8080"))
    }

    func testExtractDomainRejectsIPAddresses() {
        // Public and private IPv4/IPv6 literals are all rejected before any
        // domain lookup happens.
        XCTAssertNil(FaviconService.extractDomain(from: "http://8.8.8.8"))
        XCTAssertNil(FaviconService.extractDomain(from: "http://192.168.1.1"))
        XCTAssertNil(FaviconService.extractDomain(from: "http://[::1]:8080"))
    }

    func testExtractDomainWithPort() {
        XCTAssertEqual(FaviconService.extractDomain(from: "https://example.com:443/path"), "example.com")
    }

    func testExtractDomainWithSubdomain() {
        XCTAssertEqual(FaviconService.extractDomain(from: "https://mail.google.com"), "mail.google.com")
    }

    // MARK: - Private Domain Filtering

    func testRejectsLocalTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://myserver.local"))
    }

    func testRejectsInternalTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://wiki.internal"))
    }

    func testRejectsLanTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://nas.lan"))
    }

    func testRejectsHomeTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://router.home"))
    }

    func testRejectsLocaldomainTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://printer.localdomain"))
    }

    func testRejectsCorpTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://jira.corp"))
    }

    func testRejectsIntranetTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://portal.intranet"))
    }

    func testRejectsArpaTLD() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://1.168.192.in-addr.arpa"))
    }

    func testRejectsSingleLabelHostname() {
        XCTAssertNil(FaviconService.extractDomain(from: "http://myserver"))
    }

    func testAllowsPublicDomains() {
        XCTAssertEqual(FaviconService.extractDomain(from: "https://github.com"), "github.com")
        XCTAssertEqual(FaviconService.extractDomain(from: "https://www.example.com"), "www.example.com")
        XCTAssertEqual(FaviconService.extractDomain(from: "https://app.notion.so"), "app.notion.so")
    }

    func testIsPrivateDomainDirectly() {
        XCTAssertTrue(FaviconService.isPrivateDomain("myserver"))
        XCTAssertTrue(FaviconService.isPrivateDomain("wiki.internal"))
        XCTAssertTrue(FaviconService.isPrivateDomain("10.0.0.1"))
        XCTAssertTrue(FaviconService.isPrivateDomain("172.16.0.1"))
        XCTAssertTrue(FaviconService.isPrivateDomain("172.31.255.255"))
        XCTAssertFalse(FaviconService.isPrivateDomain("172.15.255.255"))
        XCTAssertFalse(FaviconService.isPrivateDomain("172.32.0.1"))
        XCTAssertTrue(FaviconService.isPrivateDomain("192.168.0.100"))
        XCTAssertTrue(FaviconService.isPrivateDomain("192.168.1.1"))
        XCTAssertTrue(FaviconService.isPrivateDomain("169.254.0.1"))
        XCTAssertTrue(FaviconService.isPrivateDomain("127.0.0.1"))
        XCTAssertTrue(FaviconService.isPrivateDomain("127.0.0.2"))
        XCTAssertTrue(FaviconService.isPrivateDomain("::1"))
        XCTAssertTrue(FaviconService.isPrivateDomain("fe80::1"))
        XCTAssertFalse(FaviconService.isPrivateDomain("github.com"))
        XCTAssertFalse(FaviconService.isPrivateDomain("8.8.8.8"))
    }

    // MARK: - Cache Key

    func testCacheKeyMatchesSHA256UTF8Vectors() {
        let vectors = [
            ("example.com", "a379a6f6eeafb9a55e378c118034e2751e682fab9f2d30ab13d2125586ce1947"),
            ("例え.jp", "97ce124cc09f803713ff460372441876bf57a4cea1c567de5d849a26ee263524"),
        ]
        for (domain, expected) in vectors {
            XCTAssertEqual(FaviconService.cacheKey(for: domain), expected, domain)
        }
    }

    // MARK: - Disk Cache

    func testCachedImageReturnsNilForMissing() {
        XCTAssertNil(FaviconService.cachedImage(for: "nonexistent.com"))
    }

    func testClearCacheRemovesDirectory() {
        // Create cache directory with a file
        let fm = FileManager.default
        let dir = FaviconService.cacheDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let testFile = dir.appendingPathComponent("test")
        try? Data("test".utf8).write(to: testFile)
        XCTAssertTrue(fm.fileExists(atPath: testFile.path))

        FaviconService.clearCache()
        XCTAssertFalse(fm.fileExists(atPath: dir.path))
    }

    func testCacheDirectoryLocation() {
        FaviconService.cacheContainerURLOverride = nil
        defer { FaviconService.cacheContainerURLOverride = cacheOverrideRoot }

        let dir = FaviconService.cacheDirectory
        XCTAssertTrue(dir.path.contains("favicons"))

        let groupURL = AppGroupContainer.url

        #if os(macOS)
        // The Mac extension does not need the plaintext domain fingerprint,
        // so the cache must stay in the app's own sandbox container.
        XCTAssertFalse(
            dir.path.hasPrefix(groupURL.path),
            "macOS favicon cache must not live inside the App Group container"
        )
        XCTAssertFalse(
            dir.path.contains("Group Containers"),
            "macOS favicon cache must not live in a Group Container"
        )
        XCTAssertTrue(
            dir.path.contains("Application Support"),
            "macOS favicon cache should live in the app's Application Support directory"
        )
        #else
        // iOS keeps the cache in the App Group container so the AutoFill
        // extension can read it.
        XCTAssertTrue(
            dir.path.hasPrefix(groupURL.path),
            "iOS favicon cache should live inside the App Group container"
        )
        #endif
    }

    // MARK: - Session Configuration

    func testSessionConfigurationFailsFastOnStuckConnections() {
        // Guards the QUIC-hang fix: short timeouts and no connectivity wait,
        // so a stuck HTTP/3 handshake on networks dropping UDP 443 fails in
        // seconds (and gets a TCP retry) instead of hanging for a minute.
        let config = FaviconService.sessionConfiguration()
        XCTAssertEqual(config.timeoutIntervalForRequest, FaviconService.requestTimeout)
        XCTAssertEqual(config.timeoutIntervalForResource, FaviconService.resourceTimeout)
        XCTAssertLessThanOrEqual(FaviconService.requestTimeout, 10)
        XCTAssertLessThanOrEqual(FaviconService.resourceTimeout, 30)
        XCTAssertFalse(config.waitsForConnectivity)
    }

    // MARK: - Settings

    func testShowWebsiteIconsDefaultsToFalse() {
        sharedDefaults.removeObject(forKey: showWebsiteIconsKey)
        XCTAssertFalse(SettingsService.showWebsiteIcons)
    }

    func testShowWebsiteIconsPersists() {
        SettingsService.showWebsiteIcons = true
        XCTAssertTrue(SettingsService.showWebsiteIcons)

        SettingsService.showWebsiteIcons = false
        XCTAssertFalse(SettingsService.showWebsiteIcons)
    }

    func testCacheDirectoryIsCreatedOutsideDeviceBackups() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("favicons", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

        FaviconService.prepareCacheDirectory(at: directory)
        FaviconService.prepareCacheDirectory(at: directory)

        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isExcludedFromBackupKey])
        XCTAssertEqual(values.isDirectory, true)
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }
}

@MainActor
final class FaviconLoadModelTests: XCTestCase {
    func testChangingDomainReplacesThePreviousIcon() async {
        let firstImage = PlatformImage()
        let secondImage = PlatformImage()
        var domains: [String] = []
        let model = FaviconLoadModel { domain in
            domains.append(domain)
            return domain == "first.example" ? firstImage : secondImage
        }

        await model.load(domain: "first.example")
        XCTAssertTrue(model.image === firstImage)
        await model.load(domain: "second.example")

        XCTAssertTrue(model.image === secondImage)
        XCTAssertEqual(domains, ["first.example", "second.example"])
    }

    func testStartingAnotherLoadClearsThePreviousIconBeforeItFinishes() async {
        let firstImage = PlatformImage()
        let suspended = FaviconImageSuspension()
        let model = FaviconLoadModel { domain in
            if domain == "first.example" { return firstImage }
            return await suspended.wait()
        }
        await model.load(domain: "first.example")
        let loading = Task { await model.load(domain: "second.example") }
        await suspended.waitUntilStarted()

        XCTAssertNil(model.image)
        suspended.resolve(nil)
        await loading.value
        XCTAssertNil(model.image)
    }

    func testAnEarlierResponseCannotReplaceTheCurrentDomainIcon() async {
        let firstImage = PlatformImage()
        let secondImage = PlatformImage()
        let suspended = FaviconImageSuspension()
        let model = FaviconLoadModel { domain in
            if domain == "first.example" { return await suspended.wait() }
            return secondImage
        }
        let firstLoad = Task { await model.load(domain: "first.example") }
        await suspended.waitUntilStarted()
        await model.load(domain: "second.example")
        suspended.resolve(firstImage)
        await firstLoad.value

        XCTAssertTrue(model.image === secondImage)
    }

    func testRemovingTheRequestedDomainClearsAndInvalidatesTheLoad() async {
        let suspended = FaviconImageSuspension()
        let model = FaviconLoadModel { _ in await suspended.wait() }
        let loading = Task { await model.load(domain: "first.example") }
        await suspended.waitUntilStarted()
        await model.load(domain: nil)
        suspended.resolve(PlatformImage())
        await loading.value

        XCTAssertNil(model.image)
    }

    func testACancelledLoadCannotPublishItsResponse() async {
        let suspended = FaviconImageSuspension()
        let model = FaviconLoadModel { _ in await suspended.wait() }
        let loading = Task { await model.load(domain: "first.example") }
        await suspended.waitUntilStarted()
        loading.cancel()
        suspended.resolve(PlatformImage())
        await loading.value

        XCTAssertNil(model.image)
    }
}

@MainActor
private final class FaviconImageSuspension {
    private var continuation: CheckedContinuation<PlatformImage?, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false

    func wait() async -> PlatformImage? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            hasStarted = true
            startedContinuation?.resume()
            startedContinuation = nil
        }
    }

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func resolve(_ image: PlatformImage?) {
        continuation?.resume(returning: image)
        continuation = nil
    }
}
