#if os(macOS)
import XCTest
@testable import KeeForge

@MainActor
final class BrowserHostInstallerTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private var granted: URL?
    private var cancel = false
    private var stale = false
    private var startAllowed = true
    private var starts = 0
    private var stops = 0
    private var requests: [BrowserHostInstaller.FolderGrantRequest] = []
    private var onRequest: ((BrowserHostInstaller.FolderGrantRequest) throws -> Void)?
    private var bookmarked: [URL] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "BrowserHostInstallerTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        XCTAssertEqual(starts, stops)
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func installer(app: String = "/Applications/KeeForge.app", installed: Bool = true, origins: [String] = ["chrome-extension://test/"]) -> BrowserHostInstaller {
        BrowserHostInstaller(
            defaults: defaults, home: root, appBundle: URL(fileURLWithPath: app), chromiumOrigins: origins,
            bookmarks: .init(
                create: { [unowned self] in bookmarked.append($0); return Data($0.path.utf8) },
                resolve: { [unowned self] in (URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)), stale) },
                start: { [unowned self] _ in if startAllowed { starts += 1 }; return startAllowed },
                stop: { [unowned self] _ in stops += 1 }
            ),
            isInstalled: { _ in installed },
            grantFolder: { [unowned self] request in
                requests.append(request)
                try onRequest?(request)
                return cancel ? nil : (granted ?? request.directoryToGrant)
            }
        )
    }

    private func prepare(_ browser: HostBrowser = .chrome, manifestFolder: Bool = true) throws -> URL {
        let directory = root.appendingPathComponent(browser.manifestRelativeDirectory)
        try FileManager.default.createDirectory(at: manifestFolder ? directory : directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        return directory
    }

    private let storedBookmarkKey = "browserHost.folderBookmark.chrome"

    private func manifestURL(_ directory: URL) -> URL { directory.appendingPathComponent("com.keevault.browser.json") }

    private func assertError(_ expected: BrowserHostInstallerError, operation: () async throws -> Void) async {
        do { try await operation(); XCTFail("Expected \(expected)") }
        catch { XCTAssertEqual(error as? BrowserHostInstallerError, expected) }
    }

    func testManifestExactKeysAndValuesPerFlavour() throws {
        let subject = installer()
        for browser in HostBrowser.allCases {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: subject.manifest(for: browser)) as? NSDictionary)
            let expected: NSDictionary = [
                "name": "com.keevault.browser", "description": "KeeForge browser integration",
                "path": "/Applications/KeeForge.app/Contents/MacOS/keeforge-browser-host", "type": "stdio",
                browser.isFirefox ? "allowed_extensions" : "allowed_origins": browser.isFirefox ? ["browser-extension@keeforge.com"] : ["chrome-extension://test/"]
            ]
            XCTAssertEqual(json, expected)
        }
    }

    func testSupportedBrowserDirectoriesAndDetectionIdentifiers() {
        XCTAssertEqual(HostBrowser.allCases.count, 8)
        XCTAssertEqual(Set(HostBrowser.allCases.flatMap(\.bundleIdentifiers)).count, 8)
        XCTAssertEqual(HostBrowser.arc.manifestRelativeDirectory, "Library/Application Support/Arc/User Data/NativeMessagingHosts")
        XCTAssertEqual(HostBrowser.brave.manifestRelativeDirectory, "Library/Application Support/Google/Chrome/NativeMessagingHosts",
                       "Brave for Mac reads Chrome's folder")
        XCTAssertEqual(HostBrowser.chromeBeta.bundleIdentifiers, ["com.google.Chrome.beta"])
        XCTAssertEqual(HostBrowser.firefox.manifestRelativeDirectory, "Library/Application Support/Mozilla/NativeMessagingHosts")
    }

    func testNotInstalledAndNotSetUpStates() {
        XCTAssertEqual(installer(installed: false).state(for: .chrome), .notInstalled)
        XCTAssertEqual(installer().state(for: .chrome), .notSetUp)
    }

    func testSetUpWritesAndPersistsGrantAcrossInstallerInstances() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        XCTAssertEqual(requests.first?.directoryToGrant.path, directory.path)
        XCTAssertEqual(try Data(contentsOf: manifestURL(directory)), try subject.manifest(for: .chrome))
        XCTAssertEqual(installer().state(for: .chrome), .ready)
    }

    func testWrongFolderRefused() async throws {
        let directory = try prepare()
        granted = root
        await assertError(.wrongFolder) { try await installer().setUp(.chrome) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(directory).path))
        XCTAssertEqual(installer().state(for: .chrome), .notSetUp)
    }

    func testCancelledGrant() async throws {
        _ = try prepare()
        cancel = true
        await assertError(.grantCancelled) { try await installer().setUp(.chrome) }
        XCTAssertEqual(starts, 0)
    }

    func testMissingManifestFolderCreatedUnderParentGrant() async throws {
        let directory = try prepare(manifestFolder: false)
        let subject = installer()
        try await subject.setUp(.chrome)
        XCTAssertEqual(requests.first?.directoryToGrant.path, directory.deletingLastPathComponent().path)
        XCTAssertEqual(bookmarked.map(\.path), [directory.path])
        XCTAssertEqual(defaults.data(forKey: storedBookmarkKey), Data(directory.path.utf8))
        XCTAssertEqual(installer().state(for: .chrome), .ready)
    }

    func testStoredBrowserParentGrantIsAccessLost() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        let original = try Data(contentsOf: manifestURL(directory))
        defaults.set(Data(directory.deletingLastPathComponent().path.utf8), forKey: storedBookmarkKey)
        let moved = installer(app: "/elsewhere/KeeForge.app")
        XCTAssertEqual(moved.state(for: .chrome), .accessLost)
        moved.repairAll()
        XCTAssertEqual(moved.state(for: .chrome), .accessLost)
        await assertError(.accessLost) { try moved.remove(.chrome) }
        XCTAssertEqual(try Data(contentsOf: manifestURL(directory)), original)
    }

    func testLaunchRepairOnlyFromAnApplicationsFolderWhileTheBridgeListens() {
        let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
        func may(_ path: String, listening: Bool = true) -> Bool {
            BrowserHostInstaller.mayRepairAtLaunch(appBundle: URL(fileURLWithPath: path), home: home, bridgeListening: listening)
        }
        XCTAssertTrue(may("/Applications/KeeForge.app"))
        XCTAssertTrue(may("/Applications/Utilities/KeeForge.app"))
        XCTAssertTrue(may("/Users/test/Applications/KeeForge.app"))
        XCTAssertFalse(may("/Applications/KeeForge.app", listening: false), "Off, unavailable, or served by another copy")
        XCTAssertFalse(may("/private/var/folders/xy/abc/T/AppTranslocation/1234-ABCD/d/KeeForge.app"), "Translocated")
        XCTAssertFalse(may("/Users/test/Downloads/KeeForge.app"))
        XCTAssertFalse(may("/Users/test/Library/Developer/Xcode/DerivedData/KeeForge/Build/Products/Debug/KeeForge.app"))
        XCTAssertFalse(may("/Volumes/KeeForge/KeeForge.app"), "Run from the disk image")
        XCTAssertFalse(may("/ApplicationsOld/KeeForge.app"))
        XCTAssertFalse(may("/Users/other/Applications/KeeForge.app"))
        XCTAssertFalse(may("/Applications/../Users/test/Downloads/KeeForge.app"))
    }

    func testMissingBrowserParentRefused() async {
        await assertError(.browserParentMissing) { try await installer().setUp(.chrome) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Library").path))
    }

    func testMissingAndChangedManifestNeedRepair() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        try FileManager.default.removeItem(at: manifestURL(directory))
        XCTAssertEqual(subject.state(for: .chrome), .needsRepair)
        subject.repairAll()
        XCTAssertEqual(subject.state(for: .chrome), .ready)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL(directory))) as? [String: Any])
        json["description"] = "outdated"
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL(directory))
        XCTAssertEqual(subject.state(for: .chrome), .needsRepair)
        subject.repairAll()
        XCTAssertEqual(subject.state(for: .chrome), .ready)
        XCTAssertEqual(requests.count, 1)
    }

    func testRepairAfterAppMovedWithoutPanel() async throws {
        let directory = try prepare()
        try await installer().setUp(.chrome)
        let moved = installer(app: "/Users/test/Applications/KeeForge.app")
        XCTAssertEqual(moved.state(for: .chrome), .needsRepair)
        moved.repairAll()
        XCTAssertEqual(moved.state(for: .chrome), .ready)
        XCTAssertEqual(try Data(contentsOf: manifestURL(directory)), try moved.manifest(for: .chrome))
        XCTAssertEqual(requests.count, 1)
    }

    func testStaleBookmarkReportsAccessLostAndRepairDoesNotWrite() async throws {
        let directory = try prepare()
        try await installer().setUp(.chrome)
        let original = try Data(contentsOf: manifestURL(directory))
        stale = true
        let moved = installer(app: "/elsewhere/KeeForge.app")
        XCTAssertEqual(moved.state(for: .chrome), .accessLost)
        moved.repairAll()
        XCTAssertEqual(moved.state(for: .chrome), .accessLost)
        XCTAssertEqual(try Data(contentsOf: manifestURL(directory)), original)
        XCTAssertEqual(requests.count, 1)
    }

    func testLostScopeAndDeletedFolderReportAccessLost() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        startAllowed = false
        XCTAssertEqual(subject.state(for: .chrome), .accessLost)
        startAllowed = true
        try FileManager.default.removeItem(at: directory)
        XCTAssertEqual(subject.state(for: .chrome), .accessLost)
    }

    func testRemoveOwnedManifestAndBookmark() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        try subject.remove(.chrome)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(directory).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(subject.state(for: .chrome), .notSetUp)
    }

    func testRemovingOneBrowserKeepsTheManifestAnotherStillUses() async throws {
        let directory = try prepare(.brave)
        let subject = installer()
        try await subject.setUp(.chrome)
        try await subject.setUp(.brave)

        try subject.remove(.brave)
        XCTAssertEqual(subject.state(for: .brave), .notSetUp)
        XCTAssertEqual(subject.state(for: .chrome), .ready)

        try subject.remove(.chrome)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(directory).path))
    }

    // Without Chrome, opening Brave leaves an empty Google folder, and only the user can add Chrome to it.
    func testBraveWithoutChromeAsksTheUserToCreateChromesFolder() async throws {
        let directory = root.appendingPathComponent(HostBrowser.brave.manifestRelativeDirectory, isDirectory: true)
        let chrome = directory.deletingLastPathComponent(), google = chrome.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: google, withIntermediateDirectories: true)
        let subject = installer()

        granted = google
        await assertError(.folderNotCreated) { try await subject.setUp(.brave) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: google.path), [], "KeeForge creates nothing itself")
        XCTAssertEqual(subject.state(for: .brave), .notSetUp)

        try FileManager.default.createDirectory(at: chrome, withIntermediateDirectories: false)
        granted = chrome
        try await subject.setUp(.brave)
        XCTAssertEqual(subject.state(for: .brave), .ready)
        XCTAssertEqual(requests.map(\.mustCreateFolder), [true, false])
    }

    func testAFolderCreatedInThePanelIsUsedAtOnce() async throws {
        let directory = root.appendingPathComponent(HostBrowser.brave.manifestRelativeDirectory, isDirectory: true)
        let chrome = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: chrome.deletingLastPathComponent(), withIntermediateDirectories: true)
        onRequest = { _ in try FileManager.default.createDirectory(at: chrome, withIntermediateDirectories: false) }
        let subject = installer()
        try await subject.setUp(.brave)
        XCTAssertEqual(requests.map(\.mustCreateFolder), [true])
        XCTAssertEqual(subject.state(for: .brave), .ready)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL(directory).path))
    }

    // Firefox reads Mozilla but keeps its own data elsewhere, so nothing creates that folder.
    func testFirefoxWithoutAMozillaFolderAsksTheUserToCreateIt() async throws {
        let mozilla = root.appendingPathComponent(HostBrowser.firefox.manifestRelativeDirectory, isDirectory: true).deletingLastPathComponent()
        let support = mozilla.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let subject = installer()
        granted = support
        await assertError(.folderNotCreated) { try await subject.setUp(.firefox) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path), [], "KeeForge creates nothing itself")

        granted = nil
        onRequest = { _ in try FileManager.default.createDirectory(at: mozilla, withIntermediateDirectories: false) }
        try await subject.setUp(.firefox)
        XCTAssertEqual(requests.map(\.mustCreateFolder), [true, true])
        XCTAssertEqual(requests.last?.directoryToGrant.lastPathComponent, HostBrowser.firefox.hostFolderName)
        XCTAssertEqual(subject.state(for: .firefox), .ready)
    }

    func testABrowserThatWasNeverOpenedAsksToOpenItWhateverFolderIsChosen() async throws {
        let support = root.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        granted = support
        for browser in HostBrowser.allCases where !browser.needsUserCreatedHostFolder {
            await assertError(.browserParentMissing) { try await installer().setUp(browser) }
        }
        XCTAssertFalse(requests.contains(where: \.mustCreateFolder))
    }

    func testBraveIsAskedToCreateChromesFolderOnlyInsideGoogle() async throws {
        await assertError(.browserParentMissing) { try await installer().setUp(.brave) }
        let google = root.appendingPathComponent("Library/Application Support/Google", isDirectory: true)
        try FileManager.default.createDirectory(at: google, withIntermediateDirectories: true)
        await assertError(.browserParentMissing) { try await installer().setUp(.chrome) }
        XCTAssertEqual(requests.map(\.mustCreateFolder), [false, false])
    }

    func testRemoveAllDeletesASharedManifest() async throws {
        let directory = try prepare(.brave)
        let subject = installer()
        try await subject.setUp(.chrome)
        try await subject.setUp(.brave)
        XCTAssertEqual(subject.removeAll(), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(directory).path))
    }

    func testAGrantForBravesOwnFolderAsksForAccessAgainAndNeverHoldsChromesManifest() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        let unread = root.appendingPathComponent("Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts")
        try FileManager.default.createDirectory(at: unread, withIntermediateDirectories: true)
        defaults.set(Data(unread.path.utf8), forKey: "browserHost.folderBookmark.brave")
        XCTAssertEqual(subject.state(for: .brave), .accessLost)

        try subject.remove(.chrome)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(directory).path))

        try await subject.setUp(.brave)
        XCTAssertEqual(subject.state(for: .brave), .ready)
    }

    func testForeignNameNeverOverwrittenOrRemoved() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        let foreign = Data(#"{"name":"foreign","path":"/Applications/KeeForge.app/host"}"#.utf8)
        try foreign.write(to: manifestURL(directory))
        subject.repairAll()
        XCTAssertEqual(subject.state(for: .chrome), .needsRepair)
        await assertError(.foreignManifest) { try await subject.setUp(.chrome) }
        await assertError(.foreignManifest) { try subject.remove(.chrome) }
        XCTAssertEqual(try Data(contentsOf: manifestURL(directory)), foreign)
        XCTAssertEqual(subject.state(for: .chrome), .notSetUp)
    }

    func testRemoveRefusesHostOutsideKeeForgeApp() async throws {
        let directory = try prepare()
        let subject = installer(app: "/Applications/Another.app")
        try await subject.setUp(.chrome)
        await assertError(.foreignManifest) { try subject.remove(.chrome) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL(directory).path))
    }

    func testRemoveAllContinuesAfterLostAccess() async throws {
        let chrome = try prepare()
        let firefox = try prepare(.firefox)
        let subject = installer()
        try await subject.setUp(.chrome)
        try await subject.setUp(.firefox)
        try FileManager.default.removeItem(at: chrome)
        XCTAssertEqual(subject.removeAll()[.chrome], .accessLost)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL(firefox).path))
        XCTAssertEqual(subject.state(for: .chrome), .notSetUp)
        XCTAssertEqual(subject.state(for: .firefox), .notSetUp)
    }

    func testEmptyChromiumListRefusesSetupBeforePanel() async {
        let subject = installer(origins: [])
        XCTAssertEqual(subject.state(for: .chrome), .extensionIDNotConfigured)
        await assertError(.extensionIDNotConfigured) { try await subject.setUp(.chrome) }
        XCTAssertTrue(requests.isEmpty)
        XCTAssertNoThrow(try subject.manifest(for: .firefox))
    }

    func testEveryBuildAllowsTheChromeWebStoreExtension() {
        let store = "chrome-extension://jlnelpagadpmiinbcoiiakneicmdplda/"
        XCTAssertEqual(BrowserBridgeIdentifiers.chromiumExtensionOrigins.first, store)
        // A Chromium extension ID is 32 letters a–p; anything else would never match the browser's caller origin.
        for origin in BrowserBridgeIdentifiers.chromiumExtensionOrigins {
            XCTAssertNotNil(origin.wholeMatch(of: /chrome-extension:\/\/[a-p]{32}\//), origin)
        }
    }

    func testSymlinkedManifestNeverFollowed() async throws {
        let directory = try prepare()
        let subject = installer()
        try await subject.setUp(.chrome)
        let outside = root.appendingPathComponent("outside.json")
        let original = try subject.manifest(for: .chrome)
        try original.write(to: outside)
        try FileManager.default.removeItem(at: manifestURL(directory))
        try FileManager.default.createSymbolicLink(at: manifestURL(directory), withDestinationURL: outside)
        subject.repairAll()
        XCTAssertEqual(subject.state(for: .chrome), .needsRepair)
        await assertError(.unsafeManifest) { try await subject.setUp(.chrome) }
        await assertError(.unsafeManifest) { try subject.remove(.chrome) }
        XCTAssertEqual(try Data(contentsOf: outside), original)
    }

    func testSymlinkedManifestDirectoryRefused() async throws {
        let directory = try prepare()
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)
        await assertError(.unsafeManifest) { try await installer().setUp(.chrome) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }
}
#endif
