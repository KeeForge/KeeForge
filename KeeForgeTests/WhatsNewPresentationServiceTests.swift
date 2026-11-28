import XCTest
@testable import KeeForge

@MainActor
final class WhatsNewPresentationServiceTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "WhatsNewPresentationServiceTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    func testVersion118LeadsWithRecoveryGuidanceAndFiltersPlatformFeatures() throws {
        for platform in [WhatsNewPlatform.iOS, .macOS] {
            let release = try XCTUnwrap(WhatsNewCatalog.release(version: "1.18.0", platform: platform))
            let first = try XCTUnwrap(release.features.first)
            XCTAssertEqual(first.id, "prevent-database-corruption")
            let detail = String(localized: first.detail)
            XCTAssertTrue(detail.contains("does not repair already damaged files"))
            XCTAssertTrue(detail.contains("saving entry notes"))
            XCTAssertTrue(detail.contains("readable backup"))
            XCTAssertEqual(first.link?.url.absoluteString, "https://github.com/KeeForge/kdbx-recovery")

            let ids = release.features.map(\.id)
            XCTAssertEqual(ids.count, platform == .iOS ? 6 : 7)
            XCTAssertEqual(ids.contains("database-view-menu"), platform == .iOS)
            XCTAssertEqual(ids.contains("mac-menu-bar-search"), platform == .macOS)
            XCTAssertEqual(ids.contains("mac-apple-watch-unlock"), platform == .macOS)
        }
    }

    func testReleaseIsPresentedOnlyOnceForTheSameVersion() {
        let firstPresentation = WhatsNewPresentationService.releaseToPresent(
            currentVersion: "1.10.1",
            platform: .iOS,
            defaults: defaults,
            isEnabled: true,
            uiTestingPresentationOverride: nil
        )
        let secondPresentation = WhatsNewPresentationService.releaseToPresent(
            currentVersion: "1.10.1",
            platform: .iOS,
            defaults: defaults,
            isEnabled: true,
            uiTestingPresentationOverride: nil
        )

        XCTAssertEqual(firstPresentation?.version, "1.10.1")
        XCTAssertNil(secondPresentation)
    }

    func testDisabledSettingSkipsTheReleaseWithoutClaimingIt() {
        let disabled = WhatsNewPresentationService.releaseToPresent(
            currentVersion: "1.10.1",
            platform: .iOS,
            defaults: defaults,
            isEnabled: false,
            uiTestingPresentationOverride: nil
        )
        let reenabled = WhatsNewPresentationService.releaseToPresent(
            currentVersion: "1.10.1",
            platform: .iOS,
            defaults: defaults,
            isEnabled: true,
            uiTestingPresentationOverride: nil
        )

        XCTAssertNil(disabled)
        XCTAssertEqual(reenabled?.version, "1.10.1")
    }

    func testUITestingOverridePresentsEvenWhenTheSettingIsOff() {
        let release = WhatsNewPresentationService.releaseToPresent(
            currentVersion: "1.10.1",
            platform: .iOS,
            defaults: defaults,
            isEnabled: false,
            uiTestingPresentationOverride: true
        )

        XCTAssertEqual(release?.version, "1.10.1")
    }

    func testPreviouslyPresentedVersionStaysClaimedAfterAnotherVersion() {
        let history = WhatsNewPresentationHistory(defaults: defaults)

        XCTAssertTrue(history.claimPresentation(for: "1.10.1"))
        XCTAssertTrue(history.claimPresentation(for: "1.11.0"))
        XCTAssertFalse(history.claimPresentation(for: "1.10.1"))
    }

    func testVersionWithoutFeatureContentDoesNotPresent() {
        XCTAssertNil(
            WhatsNewPresentationService.releaseToPresent(
                currentVersion: "9.9.9",
                platform: .iOS,
                defaults: defaults,
                isEnabled: true,
                uiTestingPresentationOverride: nil
            )
        )
    }

    func testVersion124CatalogShowsEachPlatformItsOwnHighlightsAndNamesTheDeviceBiometry() throws {
        let faceIDRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.24.0", platform: .iOS, deviceHasTouchID: false)
        )
        let touchIDRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.24.0", platform: .iOS, deviceHasTouchID: true)
        )
        let macOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.24.0", platform: .macOS)
        )

        XCTAssertEqual(
            faceIDRelease.features.map(\.id),
            ["grace-never-ask", "screen-recording", "relock-stays-on-unlock"]
        )
        XCTAssertEqual(macOSRelease.features.map(\.id), ["mac-grace-never-ask"])
        for index in [0, 2] {
            XCTAssertTrue(String(localized: faceIDRelease.features[index].detail).contains("Face ID"))
            XCTAssertTrue(String(localized: touchIDRelease.features[index].detail).contains("Touch ID"))
        }
    }

    func testVersion123CatalogShowsEachPlatformItsOwnHighlightsAndNamesTheDeviceBiometry() throws {
        let iOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.23.0", platform: .iOS, deviceHasTouchID: false)
        )
        let touchIDRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.23.0", platform: .iOS, deviceHasTouchID: true)
        )
        let macOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.23.0", platform: .macOS)
        )

        XCTAssertEqual(
            iOSRelease.features.map(\.id),
            ["mac-redesign", "entry-row-menu", "recycle-bin-origin", "autofill-unlock-sheet"]
        )
        XCTAssertEqual(macOSRelease.features.map(\.id), ["mac-native-app", "mac-multiple-databases"])
        XCTAssertEqual(
            iOSRelease.features.first?.link?.url.absoluteString,
            "https://github.com/KeeForge/KeeForge/releases/latest"
        )
        XCTAssertTrue(String(localized: try XCTUnwrap(iOSRelease.features.last).detail).contains("Face ID"))
        XCTAssertTrue(String(localized: try XCTUnwrap(touchIDRelease.features.last).detail).contains("Touch ID"))
    }

    func testCatalogFiltersPlatformSpecificFeatures() throws {
        let iOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.10.1", platform: .iOS)
        )
        let macOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.10.1", platform: .macOS)
        )

        XCTAssertEqual(iOSRelease.features.count, 3)
        XCTAssertEqual(macOSRelease.features.count, 2)
        XCTAssertFalse(macOSRelease.features.contains { $0.id == "autofill-setup" })
    }

    func testVersion112CatalogHasFourHighlightsAndKeepsPasskeyRegistrationIOSOnly() throws {
        let iOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.12.0", platform: .iOS)
        )
        let macOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.12.0", platform: .macOS)
        )

        XCTAssertEqual(
            iOSRelease.features.map(\.id),
            [
                "group-editor",
                "passkey-registration",
                "entry-folder-context",
                "french-spanish-localization",
            ]
        )
        XCTAssertEqual(
            macOSRelease.features.map(\.id),
            [
                "group-editor",
                "entry-folder-context",
                "french-spanish-localization",
            ]
        )
    }

    func testVersion116CatalogShowsEachPlatformItsOwnWordingInApprovedOrder() throws {
        let iOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.16.0", platform: .iOS)
        )
        let macOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.16.0", platform: .macOS)
        )

        XCTAssertEqual(
            iOSRelease.features.map(\.id),
            ["native-mac-app", "duplicate-entry", "copy-from-list"]
        )
        XCTAssertEqual(
            macOSRelease.features.map(\.id),
            ["native-mac-app-mac", "duplicate-entry-mac", "copy-from-list-mac"]
        )

        let iOSDetails = iOSRelease.features.map { String(localized: $0.detail) }
        let macDetails = macOSRelease.features.map { String(localized: $0.detail) }
        XCTAssertTrue(iOSDetails[0].contains("Mac App Store"))
        XCTAssertFalse(macDetails.contains { $0.contains("Mac App Store") })
        XCTAssertFalse(macDetails.contains { $0.contains("Touch and hold") })
        XCTAssertFalse(iOSDetails.contains { $0.contains("Right-click") })
    }

    func testVersion116IsPresentedForTheShippedMarketingVersion() {
        let release = WhatsNewPresentationService.releaseToPresent(
            currentVersion: "1.16.0",
            platform: .macOS,
            defaults: defaults,
            isEnabled: true,
            uiTestingPresentationOverride: nil
        )

        XCTAssertEqual(release?.version, "1.16.0")
    }

    func testVersion117CatalogKeepsExperimentalYubiKeyUnlockIOSOnly() throws {
        let iOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.17.0", platform: .iOS)
        )
        let macOSRelease = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.17.0", platform: .macOS)
        )

        XCTAssertEqual(
            iOSRelease.features.map(\.id),
            [
                "ftp-databases",
                "yubikey-unlock",
                "edit-custom-fields",
                "autofill-save-group",
                "japanese-localization",
            ]
        )
        XCTAssertEqual(
            macOSRelease.features.map(\.id),
            [
                "ftp-databases",
                "edit-custom-fields",
                "autofill-save-group",
                "japanese-localization",
            ]
        )

        let yubiKeyFeature = try XCTUnwrap(
            iOSRelease.features.first { $0.id == "yubikey-unlock" }
        )
        XCTAssertTrue(String(localized: yubiKeyFeature.title).contains("experimental"))
    }

    func testVersion111CatalogDoesNotClaimLaterLocalizations() throws {
        let release = try XCTUnwrap(
            WhatsNewCatalog.release(version: "1.11.0", platform: .iOS)
        )

        XCTAssertFalse(release.features.contains { $0.id == "french-localization" })
        XCTAssertFalse(release.features.contains { $0.id == "spanish-localization" })
    }

    func testUITestingCanSuppressOrForcePresentation() {
        XCTAssertNil(
            WhatsNewPresentationService.releaseToPresent(
                currentVersion: "1.10.1",
                platform: .macOS,
                defaults: defaults,
                isEnabled: true,
                uiTestingPresentationOverride: false
            )
        )

        XCTAssertNotNil(
            WhatsNewPresentationService.releaseToPresent(
                currentVersion: "1.10.1",
                platform: .macOS,
                defaults: defaults,
                isEnabled: true,
                uiTestingPresentationOverride: true
            )
        )
    }
}
