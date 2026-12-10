import XCTest
@testable import KeeForge

@MainActor
final class MacAppSuggestionServiceTests: XCTestCase {
    private var suiteName: String!
    private var testDefaults: UserDefaults!
    private var originalDefaults: UserDefaults!
    private var originalIsiOSAppOnMac: (@Sendable () -> Bool)!

    override func setUp() {
        super.setUp()
        suiteName = "MacAppSuggestionServiceTests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
        originalDefaults = MacAppSuggestionService.defaults
        originalIsiOSAppOnMac = MacAppSuggestionService.isiOSAppOnMac
        MacAppSuggestionService.defaults = testDefaults
    }

    override func tearDown() {
        MacAppSuggestionService.isiOSAppOnMac = originalIsiOSAppOnMac
        MacAppSuggestionService.defaults = originalDefaults
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Platform

    /// The unit suites run on an iOS simulator and in the native Mac app,
    /// neither of which is the iOS app on a Mac.
    func testSuggestionIsUnavailableOnTheHostPlatform() {
        XCTAssertFalse(MacAppSuggestionService.isSuggestionAvailable)
    }

    // MARK: - isDismissed

    func testDismissalStartsFalse() {
        XCTAssertFalse(MacAppSuggestionService.isDismissed)
    }

    // MARK: - Destination

    func testDestinationIsTheAppStoreListing() {
        XCTAssertEqual(
            MacAppSuggestionService.appStoreURL?.absoluteString,
            "https://apps.apple.com/app/id6759309295"
        )
    }
}
