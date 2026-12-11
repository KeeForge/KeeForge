#if os(macOS)
import XCTest
@testable import KeeForge

/// The notice is the whole of the iPad-on-Mac transition, so the only things
/// worth pinning are that it appears for an upgrading install, never for a
/// fresh one, and never twice.
@MainActor
final class MacTransitionNoticeServiceTests: XCTestCase {
    func testClaimPresentationHandlesFirstLaunchAndRelaunchByLegacyState() throws {
        let rows: [(String, MacTransitionNoticeService.LegacyState, Bool)] = [
            ("legacy list present", .listPresent, true),
            ("fresh install consumes claim", .freshInstall, false),
            ("app group container unavailable", .containerUnavailable, true),
        ]

        for (label, initialState, expectedFirstClaim) in rows {
            let suiteName = "MacTransitionNoticeServiceTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            XCTAssertEqual(
                MacTransitionNoticeService.claimPresentation(defaults: defaults, legacyState: initialState),
                expectedFirstClaim,
                "First launch (\(label))"
            )
            XCTAssertFalse(
                MacTransitionNoticeService.claimPresentation(defaults: defaults, legacyState: .listPresent),
                "Later launch never presents once the claim is spent (\(label))"
            )
        }
    }
}
#endif
