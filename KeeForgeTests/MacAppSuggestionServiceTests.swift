import XCTest
@testable import KeeForge

@MainActor
final class MacAppSuggestionServiceTests: XCTestCase {
    // MARK: - Platform

    /// The unit suites run on an iOS simulator and in the native Mac app,
    /// neither of which is the iOS app on a Mac.
    func testSuggestionIsUnavailableOnTheHostPlatform() {
        XCTAssertFalse(MacAppSuggestionService.isSuggestionAvailable)
    }

    // MARK: - Destination

    func testDestinationIsTheAppStoreListing() {
        XCTAssertEqual(
            MacAppSuggestionService.appStoreURL?.absoluteString,
            "https://apps.apple.com/app/id6759309295"
        )
    }
}
