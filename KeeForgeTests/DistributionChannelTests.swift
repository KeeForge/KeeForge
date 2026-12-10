import XCTest
@testable import KeeForge

/// The channel seam decides what a build is *allowed* to contain, so these
/// assertions are about the build itself, not about runtime state. They fail
/// loudly if the `KEEFORGE_DIRECT_DOWNLOAD` condition is ever set on the wrong
/// target — which would either ship Sparkle to the App Store or ship a direct
/// build that tries to talk to StoreKit.
final class DistributionChannelTests: XCTestCase {

    func testChannelMatchesHostBundlePackaging() {
        #if os(macOS)
        let hasSparkleFramework = Bundle.main.privateFrameworksURL.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("Sparkle.framework").path)
        } ?? false
        let sparkleAutoChecks = (Bundle.main.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? String) == "YES"
        XCTAssertEqual(
            hasSparkleFramework,
            sparkleAutoChecks,
            "Sparkle.framework embedding and SUEnableAutomaticChecks must stay in sync"
        )
        let expectedChannel: DistributionChannel = hasSparkleFramework ? .directDownload : .appStore
        XCTAssertEqual(DistributionChannel.current, expectedChannel)
        XCTAssertEqual(DistributionChannel.supportsStoreKit, !hasSparkleFramework)
        #else
        XCTAssertEqual(DistributionChannel.current, .appStore)
        XCTAssertTrue(DistributionChannel.supportsStoreKit)
        #endif
    }

}
