import XCTest
@testable import KeeForge

/// The channel seam decides what a build is *allowed* to contain, so these
/// assertions are about the build itself, not about runtime state. They fail
/// loudly if the `KEEFORGE_DIRECT_DOWNLOAD` condition is ever set on the wrong
/// target — which would either ship Sparkle to the App Store or ship a direct
/// build that tries to talk to StoreKit.
final class DistributionChannelTests: XCTestCase {

    func testChannelMatchesCompilationCondition() {
        #if KEEFORGE_DIRECT_DOWNLOAD
        XCTAssertEqual(DistributionChannel.current, .directDownload)
        XCTAssertFalse(DistributionChannel.supportsStoreKit)
        #else
        XCTAssertEqual(DistributionChannel.current, .appStore)
        XCTAssertTrue(DistributionChannel.supportsStoreKit)
        #endif
    }

}
