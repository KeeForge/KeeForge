import XCTest
@testable import KeeForge
#if canImport(AppKit)
import AppKit
#endif

final class SettingsServiceTests: XCTestCase {
    private let autoLockKey = "KeeForge.autoLockTimeout"
    private let lockOnBackgroundKey = "KeeForge.lockOnBackground"
    private let clipboardKey = "KeeForge.clipboardTimeout"
    private let authenticationGraceKey = "KeeForge.authenticationGracePeriod"
    private let autoUnlockWithFaceIDKey = "KeeForge.autoUnlockWithFaceID"
    private let showDatabaseUsageStatsKey = "KeeForge.showDatabaseUsageStats"
    private let showWhatsNewAfterUpdatesKey = "KeeForge.showWhatsNewAfterUpdates"
    private let quickAutoFillEnabledKey = "KeeForge.quickAutoFillEnabled"
    private let autoFillCopyTOTPKey = "KeeForge.autoFillCopyTOTP"
    private let appearanceModeKey = "KeeForge.appearanceMode"
    private let appAccentColorKey = "KeeForge.appAccentColor"
    private let hasTippedKey = "KeeForge.hasTipped"
    private let macLockPolicyKey = "KeeForge.macLockPolicy"
    private let blockScreenCaptureKey = "KeeForge.blockScreenCapture"
    private let searchProtectedFieldsKey = "KeeForge.searchProtectedFields"
    private let macMenuBarQuickAccessKey = "KeeForge.macMenuBarQuickAccess"
    private let macQuickSearchShortcutKey = "KeeForge.macQuickSearchShortcut"
    private let macBackgroundLockDelayKey = "KeeForge.macBackgroundLockDelay"
    private let passwordGeneratorOptionsKey = "KeeForge.passwordGeneratorOptions"

    private var allKeys: [String] {
        [
            autoLockKey,
            lockOnBackgroundKey,
            clipboardKey,
            authenticationGraceKey,
            autoUnlockWithFaceIDKey,
            showDatabaseUsageStatsKey,
            showWhatsNewAfterUpdatesKey,
            quickAutoFillEnabledKey,
            autoFillCopyTOTPKey,
            appearanceModeKey,
            appAccentColorKey,
            hasTippedKey,
            macLockPolicyKey,
            macBackgroundLockDelayKey,
            blockScreenCaptureKey,
            searchProtectedFieldsKey,
            macMenuBarQuickAccessKey,
            macQuickSearchShortcutKey,
            passwordGeneratorOptionsKey,
        ]
    }
    private var savedStandardDefaults: [String: Any] = [:]
    private var savedSharedDefaults: [String: Any] = [:]

    private var sharedDefaults: UserDefaults {
        AppGroupContainer.defaults
    }

    override func setUp() {
        super.setUp()
        savedStandardDefaults = [:]
        savedSharedDefaults = [:]
        for key in allKeys {
            savedStandardDefaults[key] = UserDefaults.standard.object(forKey: key)
            savedSharedDefaults[key] = sharedDefaults.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
            sharedDefaults.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for key in allKeys {
            if let value = savedStandardDefaults[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            if let value = savedSharedDefaults[key] {
                sharedDefaults.set(value, forKey: key)
            } else {
                sharedDefaults.removeObject(forKey: key)
            }
        }
        super.tearDown()
    }

    func testBrowserBridgeEnabledDefaultsOffAndPersistsInInjectedSuite() throws {
        let suite = "SettingsServiceTests.browserBridge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(SettingsService.browserBridgeEnabled(in: defaults))
        SettingsService.setBrowserBridgeEnabled(true, in: defaults)
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(SettingsService.browserBridgeEnabled(in: reloaded))
        SettingsService.setBrowserBridgeEnabled(false, in: reloaded)
        XCTAssertFalse(SettingsService.browserBridgeEnabled(in: defaults))
    }

    // MARK: - Defaults

    func testMacBackgroundDelayDefaultsToImmediatelyAndRoundTripsLocally() {
        let key = "KeeForge.macBackgroundLockDelay"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(SettingsService.macBackgroundLockDelay, .immediately)
        for delay in SettingsService.MacBackgroundLockDelay.allCases {
            SettingsService.macBackgroundLockDelay = delay
            XCTAssertEqual(SettingsService.macBackgroundLockDelay, delay)
        }
        UserDefaults.standard.set(42, forKey: key)
        XCTAssertEqual(SettingsService.macBackgroundLockDelay, .immediately)
    }

    #if os(iOS)
    func testAutoLockTimeoutDefaultsToImmediately() {
        UserDefaults.standard.removeObject(forKey: autoLockKey)
        XCTAssertEqual(SettingsService.autoLockTimeout, .immediately)
        XCTAssertEqual(
            SettingsService.AutoLockTimeout.allCases,
            [.immediately, .thirtySeconds, .oneMinute, .fiveMinutes, .never]
        )
    }

    func testStoredImmediatelyStaysImmediately() {
        UserDefaults.standard.set("Immediately", forKey: autoLockKey)
        XCTAssertEqual(SettingsService.autoLockTimeout, .immediately)
    }
    #else
    func testMacAutoLockTimeoutDefaultsToFiveMinutesWithoutImmediately() {
        UserDefaults.standard.removeObject(forKey: autoLockKey)
        XCTAssertEqual(SettingsService.autoLockTimeout, .fiveMinutes)
        XCTAssertEqual(SettingsService.AutoLockTimeout.allCases, [.thirtySeconds, .oneMinute, .fiveMinutes, .never])
    }

    func testMacStoredImmediatelyReadsAsFiveMinutes() {
        UserDefaults.standard.set("Immediately", forKey: autoLockKey)
        XCTAssertEqual(SettingsService.autoLockTimeout, .fiveMinutes)
    }
    #endif

    #if os(macOS)
    func testAuthenticationGracePeriodDefaultsToNeverAskOnMac() {
        UserDefaults.standard.removeObject(forKey: authenticationGraceKey)
        XCTAssertEqual(SettingsService.AuthenticationGracePeriod.defaultValue, .never)
        XCTAssertEqual(SettingsService.authenticationGracePeriod, .never)
    }
    #else
    func testAuthenticationGracePeriodDefaultsToAlwaysAskOnIOS() {
        UserDefaults.standard.removeObject(forKey: authenticationGraceKey)
        XCTAssertEqual(SettingsService.AuthenticationGracePeriod.defaultValue, .alwaysAsk)
        XCTAssertEqual(SettingsService.authenticationGracePeriod, .alwaysAsk)
    }
    #endif

    func testExplicitAlwaysAskOverridesThePlatformDefault() {
        UserDefaults.standard.set("alwaysAsk", forKey: authenticationGraceKey)
        XCTAssertEqual(SettingsService.authenticationGracePeriod, .alwaysAsk)
    }

    func testClipboardTimeoutDefaultsToThirtySeconds() {
        UserDefaults.standard.removeObject(forKey: clipboardKey)
        XCTAssertEqual(SettingsService.clipboardTimeout, .thirtySeconds)
    }

    func testLockOnBackgroundDefaultsToOn() {
        UserDefaults.standard.removeObject(forKey: lockOnBackgroundKey)
        XCTAssertTrue(SettingsService.lockOnBackground)
    }

    func testAutoUnlockWithFaceIDDefaultsToOff() {
        sharedDefaults.removeObject(forKey: autoUnlockWithFaceIDKey)
        XCTAssertFalse(SettingsService.autoUnlockWithFaceID)
    }

    func testSearchProtectedFieldsDefaultsToOnAndPersists() {
        UserDefaults.standard.removeObject(forKey: searchProtectedFieldsKey)
        XCTAssertTrue(SettingsService.searchProtectedFields)
        SettingsService.searchProtectedFields = false
        XCTAssertFalse(SettingsService.searchProtectedFields)
        SettingsService.searchProtectedFields = true
        XCTAssertTrue(SettingsService.searchProtectedFields)
    }

    func testShowDatabaseUsageStatsDefaultsToOn() {
        UserDefaults.standard.removeObject(forKey: showDatabaseUsageStatsKey)
        XCTAssertTrue(SettingsService.showDatabaseUsageStats)
    }

    func testAppearanceModeDefaultsToSystem() {
        UserDefaults.standard.removeObject(forKey: appearanceModeKey)
        XCTAssertEqual(SettingsService.appearanceMode, .system)
    }

    func testAppAccentColorDefaultsToAssetColor() {
        UserDefaults.standard.removeObject(forKey: appAccentColorKey)
        XCTAssertNil(SettingsService.appAccentColor)
    }

    func testHasTippedDefaultsToFalse() {
        UserDefaults.standard.removeObject(forKey: hasTippedKey)
        XCTAssertFalse(SettingsService.hasTipped)
    }

    // MARK: - Round-trip persistence

    func testAutoLockTimeoutPersists() {
        for value in SettingsService.AutoLockTimeout.allCases {
            SettingsService.autoLockTimeout = value
            XCTAssertEqual(SettingsService.autoLockTimeout, value, "Failed for \(value.rawValue)")
        }
    }

    func testAuthenticationGracePeriodPersists() {
        for value in SettingsService.AuthenticationGracePeriod.allCases {
            SettingsService.authenticationGracePeriod = value
            XCTAssertEqual(SettingsService.authenticationGracePeriod, value, "Failed for \(value.rawValue)")
        }
    }

    func testClipboardTimeoutPersists() {
        for value in SettingsService.ClipboardTimeout.allCases {
            SettingsService.clipboardTimeout = value
            XCTAssertEqual(SettingsService.clipboardTimeout, value, "Failed for \(value.rawValue)")
        }
    }

    func testLockOnBackgroundPersists() {
        SettingsService.lockOnBackground = true
        XCTAssertTrue(SettingsService.lockOnBackground)

        SettingsService.lockOnBackground = false
        XCTAssertFalse(SettingsService.lockOnBackground)
    }

    func testAutoUnlockWithFaceIDPersists() {
        SettingsService.autoUnlockWithFaceID = true
        XCTAssertTrue(SettingsService.autoUnlockWithFaceID)

        SettingsService.autoUnlockWithFaceID = false
        XCTAssertFalse(SettingsService.autoUnlockWithFaceID)
    }

    func testShowWhatsNewAfterUpdatesDefaultsToOnAndPersists() {
        UserDefaults.standard.removeObject(forKey: showWhatsNewAfterUpdatesKey)
        XCTAssertTrue(SettingsService.showWhatsNewAfterUpdates)

        SettingsService.showWhatsNewAfterUpdates = false
        XCTAssertFalse(SettingsService.showWhatsNewAfterUpdates)
    }

    func testShowDatabaseUsageStatsPersists() {
        SettingsService.showDatabaseUsageStats = true
        XCTAssertTrue(SettingsService.showDatabaseUsageStats)

        SettingsService.showDatabaseUsageStats = false
        XCTAssertFalse(SettingsService.showDatabaseUsageStats)
    }

    func testAppearanceModePersists() {
        for value in SettingsService.AppearanceMode.allCases {
            SettingsService.appearanceMode = value
            XCTAssertEqual(SettingsService.appearanceMode, value, "Failed for \(value.rawValue)")
        }
    }

    func testAppAccentColorPersistsAndClears() {
        let color = SettingsService.AppAccentColor(red: 0.2, green: 0.4, blue: 0.6)

        SettingsService.appAccentColor = color
        XCTAssertEqual(SettingsService.appAccentColor, color)
        XCTAssertEqual(UserDefaults.standard.string(forKey: appAccentColorKey), "336699")

        SettingsService.appAccentColor = nil
        XCTAssertNil(SettingsService.appAccentColor)
        XCTAssertNil(UserDefaults.standard.object(forKey: appAccentColorKey))
    }

    func testHasTippedPersists() {
        SettingsService.hasTipped = true
        XCTAssertTrue(SettingsService.hasTipped)

        SettingsService.hasTipped = false
        XCTAssertFalse(SettingsService.hasTipped)
    }

    // MARK: - Seconds values

    func testAutoLockTimeoutSeconds() {
        #if os(iOS)
        XCTAssertEqual(SettingsService.AutoLockTimeout.immediately.seconds, 0)
        #endif
        XCTAssertEqual(SettingsService.AutoLockTimeout.thirtySeconds.seconds, 30)
        XCTAssertEqual(SettingsService.AutoLockTimeout.oneMinute.seconds, 60)
        XCTAssertEqual(SettingsService.AutoLockTimeout.fiveMinutes.seconds, 300)
        XCTAssertNil(SettingsService.AutoLockTimeout.never.seconds)
    }

    /// Never Ask alone has no time limit; Always Ask's grant lasts no time.
    func testAuthenticationGracePeriodDurations() {
        XCTAssertEqual(SettingsService.AuthenticationGracePeriod.alwaysAsk.duration, .zero)
        XCTAssertEqual(SettingsService.AuthenticationGracePeriod.thirtySeconds.duration, .seconds(30))
        XCTAssertEqual(SettingsService.AuthenticationGracePeriod.oneMinute.duration, .seconds(60))
        XCTAssertEqual(SettingsService.AuthenticationGracePeriod.fiveMinutes.duration, .seconds(300))
        XCTAssertNil(SettingsService.AuthenticationGracePeriod.never.duration)
        XCTAssertEqual(
            SettingsService.AuthenticationGracePeriod.allCases,
            [.alwaysAsk, .thirtySeconds, .oneMinute, .fiveMinutes, .never]
        )
    }

    func testClipboardTimeoutSeconds() {
        XCTAssertEqual(SettingsService.ClipboardTimeout.tenSeconds.seconds, 10)
        XCTAssertEqual(SettingsService.ClipboardTimeout.thirtySeconds.seconds, 30)
        XCTAssertEqual(SettingsService.ClipboardTimeout.oneMinute.seconds, 60)
        XCTAssertNil(SettingsService.ClipboardTimeout.never.seconds)
    }

    // MARK: - Invalid raw value fallback

    func testAutoLockTimeoutFallsBackOnInvalidValue() {
        UserDefaults.standard.set("bogus", forKey: autoLockKey)
        XCTAssertEqual(SettingsService.autoLockTimeout, .defaultValue)
    }

    func testAuthenticationGracePeriodFallsBackToAlwaysAskOnInvalidValue() {
        UserDefaults.standard.set("forever", forKey: authenticationGraceKey)
        XCTAssertEqual(SettingsService.authenticationGracePeriod, .alwaysAsk)
    }

    func testClipboardTimeoutFallsBackOnInvalidValue() {
        UserDefaults.standard.set("bogus", forKey: clipboardKey)
        XCTAssertEqual(SettingsService.clipboardTimeout, .thirtySeconds)
    }

    func testAppearanceModeFallsBackOnInvalidValue() {
        UserDefaults.standard.set("bogus", forKey: appearanceModeKey)
        XCTAssertEqual(SettingsService.appearanceMode, .system)
    }

    func testAppAccentColorFallsBackOnInvalidValue() {
        UserDefaults.standard.set("not-a-color", forKey: appAccentColorKey)
        XCTAssertNil(SettingsService.appAccentColor)
    }

    func testAppAccentColorClampsAndRoundTripsRGBComponents() {
        let color = SettingsService.AppAccentColor(red: -1, green: 0.5, blue: 2)

        XCTAssertEqual(color.rawValue, "0080FF")
        XCTAssertEqual(SettingsService.AppAccentColor(rawValue: color.rawValue), color)
    }

    // MARK: - macOS Lock Policy

    func testMacLockPolicyDefaultsToScreenLockOrSleep() {
        UserDefaults.standard.removeObject(forKey: macLockPolicyKey)
        XCTAssertEqual(SettingsService.macLockPolicy, .screenLockOrSleep)
    }

    func testMacLockPolicyPersists() {
        for value in SettingsService.MacLockPolicy.allCases {
            SettingsService.macLockPolicy = value
            XCTAssertEqual(SettingsService.macLockPolicy, value, "Failed for \(value.rawValue)")
        }
    }

    func testMacLockPolicyFallsBackOnInvalidValue() {
        UserDefaults.standard.set("bogus", forKey: macLockPolicyKey)
        XCTAssertEqual(SettingsService.macLockPolicy, .screenLockOrSleep)
    }

    // MARK: - macOS Menu Bar Quick Access

    func testMenuBarQuickAccessIsOffAndUnboundByDefault() {
        UserDefaults.standard.removeObject(forKey: macMenuBarQuickAccessKey)
        UserDefaults.standard.removeObject(forKey: macQuickSearchShortcutKey)
        XCTAssertFalse(SettingsService.macMenuBarQuickAccessEnabled)
        XCTAssertNil(SettingsService.macQuickSearchShortcut)
    }

    func testMenuBarQuickAccessSettingsPersist() {
        let shortcut = SettingsService.MacHotKey(keyCode: 40, carbonModifiers: 0x0900, keyLabel: "K")

        SettingsService.macMenuBarQuickAccessEnabled = true
        SettingsService.macQuickSearchShortcut = shortcut
        XCTAssertTrue(SettingsService.macMenuBarQuickAccessEnabled)
        XCTAssertEqual(SettingsService.macQuickSearchShortcut, shortcut)

        SettingsService.macQuickSearchShortcut = nil
        XCTAssertNil(UserDefaults.standard.object(forKey: macQuickSearchShortcutKey))
    }

    func testAnUnreadableShortcutReadsAsUnset() {
        UserDefaults.standard.set(Data("not json".utf8), forKey: macQuickSearchShortcutKey)
        XCTAssertNil(SettingsService.macQuickSearchShortcut)
    }

    // MARK: - Quick AutoFill

    func testQuickAutoFillEnabledDefaultsToTrue() {
        sharedDefaults.removeObject(forKey: quickAutoFillEnabledKey)
        XCTAssertTrue(SettingsService.quickAutoFillEnabled)
    }

    func testQuickAutoFillEnabledPersistsInSharedDefaults() {
        SettingsService.quickAutoFillEnabled = true
        XCTAssertTrue(SettingsService.quickAutoFillEnabled)
        XCTAssertEqual(sharedDefaults.object(forKey: quickAutoFillEnabledKey) as? Bool, true)
        XCTAssertNil(UserDefaults.standard.object(forKey: quickAutoFillEnabledKey))

        SettingsService.quickAutoFillEnabled = false
        XCTAssertFalse(SettingsService.quickAutoFillEnabled)
        XCTAssertEqual(sharedDefaults.object(forKey: quickAutoFillEnabledKey) as? Bool, false)
        XCTAssertNil(UserDefaults.standard.object(forKey: quickAutoFillEnabledKey))
    }

    // MARK: - Copy verification code on AutoFill

    func testAutoFillCopyTOTPDefaultsToFalse() {
        sharedDefaults.removeObject(forKey: autoFillCopyTOTPKey)
        XCTAssertFalse(SettingsService.autoFillCopyTOTP, "Clipboard copy on AutoFill must be opt-in")
    }

    func testAutoFillCopyTOTPPersistsInSharedDefaults() {
        // The AutoFill extension reads this, so it must live in the App Group.
        SettingsService.autoFillCopyTOTP = true
        XCTAssertTrue(SettingsService.autoFillCopyTOTP)
        XCTAssertEqual(sharedDefaults.object(forKey: autoFillCopyTOTPKey) as? Bool, true)
        XCTAssertNil(UserDefaults.standard.object(forKey: autoFillCopyTOTPKey))

        SettingsService.autoFillCopyTOTP = false
        XCTAssertFalse(SettingsService.autoFillCopyTOTP)
        XCTAssertEqual(sharedDefaults.object(forKey: autoFillCopyTOTPKey) as? Bool, false)
        XCTAssertNil(UserDefaults.standard.object(forKey: autoFillCopyTOTPKey))
    }

    // MARK: - Clipboard timeout App Group migration

    func testClipboardTimeoutWritesToSharedDefaults() {
        SettingsService.clipboardTimeout = .oneMinute
        XCTAssertEqual(
            sharedDefaults.string(forKey: clipboardKey),
            SettingsService.ClipboardTimeout.oneMinute.rawValue
        )
    }

    func testClipboardTimeoutMigratesLegacyStandardValue() {
        // Pre-migration installs stored this app-locally; the first read must
        // honor it and copy it into the App Group so AutoFill sees it too.
        UserDefaults.standard.set(
            SettingsService.ClipboardTimeout.tenSeconds.rawValue,
            forKey: clipboardKey
        )
        XCTAssertNil(sharedDefaults.string(forKey: clipboardKey), "Precondition: nothing in the group yet")

        XCTAssertEqual(SettingsService.clipboardTimeout, .tenSeconds)
        XCTAssertEqual(
            sharedDefaults.string(forKey: clipboardKey),
            SettingsService.ClipboardTimeout.tenSeconds.rawValue,
            "The legacy value must be migrated into the App Group suite"
        )
    }

    func testClipboardTimeoutSharedValueWinsOverLegacyValue() {
        UserDefaults.standard.set(
            SettingsService.ClipboardTimeout.tenSeconds.rawValue,
            forKey: clipboardKey
        )
        sharedDefaults.set(
            SettingsService.ClipboardTimeout.oneMinute.rawValue,
            forKey: clipboardKey
        )

        XCTAssertEqual(SettingsService.clipboardTimeout, .oneMinute)
        XCTAssertEqual(
            sharedDefaults.string(forKey: clipboardKey),
            SettingsService.ClipboardTimeout.oneMinute.rawValue,
            "A migrated-away legacy value must not overwrite the group value"
        )
    }

    // MARK: - Block Screen Capture

    func testBlockScreenCaptureDefaultsToOn() {
        UserDefaults.standard.removeObject(forKey: blockScreenCaptureKey)
        XCTAssertTrue(SettingsService.blockScreenCapture)
    }

    func testBlockScreenCapturePersists() {
        SettingsService.blockScreenCapture = false
        XCTAssertFalse(SettingsService.blockScreenCapture)

        SettingsService.blockScreenCapture = true
        XCTAssertTrue(SettingsService.blockScreenCapture)
    }

    func testBlockScreenCaptureUsesStandardDefaults() {
        // App-local (per-device UI preference), not App Group-shared.
        SettingsService.blockScreenCapture = false
        XCTAssertEqual(UserDefaults.standard.object(forKey: blockScreenCaptureKey) as? Bool, false)
        XCTAssertNil(sharedDefaults.object(forKey: blockScreenCaptureKey))
    }

    // MARK: - Password Generator Options

    func testPasswordGeneratorOptionsDefaultToGeneratorDefaults() {
        sharedDefaults.removeObject(forKey: passwordGeneratorOptionsKey)
        XCTAssertEqual(SettingsService.passwordGeneratorOptions, PasswordGenerator.Options())
    }

    func testPasswordGeneratorOptionsPersist() {
        let options = PasswordGenerator.Options(
            mode: .passphrase,
            wordCount: 8,
            separator: "::",
            length: 42,
            includeUppercase: false,
            includeLowercase: true,
            includeDigits: true,
            includeSymbols: false,
            excludeAmbiguous: false,
            excludedCharacters: "xyz"
        )

        SettingsService.passwordGeneratorOptions = options

        XCTAssertEqual(SettingsService.passwordGeneratorOptions, options)
    }

    func testPasswordGeneratorOptionsUseSharedDefaults() {
        // App Group-shared so the AutoFill extensions generate with the same
        // settings the app's generator sheet last used.
        SettingsService.passwordGeneratorOptions = PasswordGenerator.Options(length: 31)

        XCTAssertNotNil(sharedDefaults.object(forKey: passwordGeneratorOptionsKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: passwordGeneratorOptionsKey))
    }

    func testPasswordGeneratorOptionsFallBackToDefaultsWhenStoredValueIsUnreadable() {
        sharedDefaults.set(Data("not json".utf8), forKey: passwordGeneratorOptionsKey)

        XCTAssertEqual(SettingsService.passwordGeneratorOptions, PasswordGenerator.Options())
    }

    func testPasswordGeneratorOptionsKeepStoredFieldsWhenOneIsMissing() {
        // A payload written before a newer option existed keeps the choices the
        // user did make instead of resetting every option.
        let stored = #"{"length":48,"includeUppercase":false,"includeLowercase":true,"includeDigits":true,"includeSymbols":false}"#
        sharedDefaults.set(Data(stored.utf8), forKey: passwordGeneratorOptionsKey)

        let options = SettingsService.passwordGeneratorOptions

        XCTAssertEqual(options.length, 48)
        XCTAssertFalse(options.includeUppercase)
        XCTAssertFalse(options.includeSymbols)
        XCTAssertTrue(options.excludeAmbiguous)
        XCTAssertEqual(options.mode, .characters)
        XCTAssertEqual(options.wordCount, 6)
        XCTAssertEqual(options.separator, "-")
        XCTAssertEqual(options.excludedCharacters, "")
    }

    // MARK: - Screen Protection Policy (macOS)

    #if os(macOS)
    func testWindowSharingTypeMapsToBlockCapture() {
        XCTAssertEqual(ScreenProtectionService.windowSharingType(blockCapture: true), .none)
        XCTAssertEqual(ScreenProtectionService.windowSharingType(blockCapture: false), .readOnly)
    }

    func testPrivacyCoverIncludesSettingsWindow() {
        // The SSH Agent tab can show vault titles and key fingerprints.
        for hides in [true, false] {
            XCTAssertTrue(ScreenProtectionService.shouldPrivacyCover(windowIdentifier: "settings", hidesInactiveWindows: hides))
        }
    }

    func testPrivacyCoverFollowsTheSettingOnVaultAndUnknownWindows() {
        for identifier in [nil, "main"] {
            XCTAssertTrue(ScreenProtectionService.shouldPrivacyCover(windowIdentifier: identifier, hidesInactiveWindows: true))
            XCTAssertFalse(ScreenProtectionService.shouldPrivacyCover(windowIdentifier: identifier, hidesInactiveWindows: false))
        }
    }

    @MainActor
    func testTheSettingUncoversDatabaseWindowsButNeverSettings() {
        var hidesInactiveWindows = false
        let service = ScreenProtectionService(hidesInactiveWindows: { hidesInactiveWindows })
        let database = makeWindow(identifier: "database.test")
        let settings = makeWindow(identifier: ScreenProtectionService.settingsWindowIdentifier)
        defer { service.hideShield() }
        func isCovered(_ window: NSWindow) -> Bool { window.childWindows?.isEmpty == false }

        service.showShield()
        XCTAssertFalse(isCovered(database))
        XCTAssertTrue(isCovered(settings))

        service.hideShield()
        XCTAssertFalse(isCovered(settings))

        // Read at each deactivation, so turning it back on needs no relaunch.
        hidesInactiveWindows = true
        service.showShield()
        XCTAssertTrue(isCovered(database))
        XCTAssertTrue(isCovered(settings))
    }

    @MainActor
    private func makeWindow(identifier: String) -> NSWindow {
        let window = ReportedVisibleWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 150),
                                           styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(identifier)
        return window
    }

    /// Only visible windows get a cover, and unit tests order none on screen.
    private final class ReportedVisibleWindow: NSWindow {
        override var isVisible: Bool { true }
    }

    @MainActor
    func testPrivacyCoverWindowTakesParentShapeAndStaysInert() {
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        parent.toolbar = NSToolbar(identifier: "PrivacyCoverTest")
        parent.toolbarStyle = .preference

        let cover = ScreenProtectionService.makeCoverWindow(over: parent, blockCapture: true)

        // Titled with the parent's toolbar style, so the system rounds it the same way.
        XCTAssertTrue(cover.styleMask.contains(.titled))
        XCTAssertTrue(cover.styleMask.contains(.fullSizeContentView))
        XCTAssertNotNil(cover.toolbar)
        XCTAssertEqual(cover.toolbarStyle, .preference)
        XCTAssertEqual(cover.frame, parent.frame)
        XCTAssertEqual(cover.titleVisibility, .hidden)
        XCTAssertTrue(cover.titlebarAppearsTransparent)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            XCTAssertEqual(cover.standardWindowButton(button)?.isHidden ?? true, true)
        }
        // The blur fills the titlebar area too.
        XCTAssertTrue(cover.contentView is NSVisualEffectView)
        XCTAssertEqual(cover.contentView?.frame.size, cover.frame.size)

        // It never takes focus, clicks, or a Window menu item.
        XCTAssertFalse(cover.canBecomeKey)
        XCTAssertFalse(cover.canBecomeMain)
        XCTAssertTrue(cover.ignoresMouseEvents)
        XCTAssertTrue(cover.isExcludedFromWindowsMenu)
        XCTAssertEqual(cover.sharingType, .none)

        parent.toolbar = nil
        XCTAssertNil(ScreenProtectionService.makeCoverWindow(over: parent, blockCapture: false).toolbar)
    }
    #endif

}
