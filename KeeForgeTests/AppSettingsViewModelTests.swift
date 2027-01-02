import XCTest
@testable import KeeForge

@MainActor
final class AppSettingsViewModelTests: XCTestCase {
    private let keys = [
        "autoLockTimeout", "lockOnBackground", "clipboardTimeout", "authenticationGracePeriod",
        "autoUnlockWithFaceID", "quickUnlockPasswordInterval",
        "showWebsiteIcons", "showDatabaseUsageStats", "showPasswordStrengthInLists", "showWhatsNewAfterUpdates", "appearanceMode", "appAccentColor",
        "quickAutoFillEnabled", "autoFillCopyTOTP", "sortOrder", "sortAscending",
        "macLockPolicy", "macBackgroundLockDelay", "blockScreenCapture", "searchProtectedFields", "hideKeyFileName",
        "hideInactiveWindows",
    ].map { "KeeForge.\($0)" }
    private var savedStandard: [String: Any] = [:]
    private var savedShared: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        for key in keys {
            savedStandard[key] = UserDefaults.standard.object(forKey: key)
            savedShared[key] = AppGroupContainer.defaults.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
            AppGroupContainer.defaults.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        for key in keys {
            UserDefaults.standard.set(savedStandard[key], forKey: key)
            AppGroupContainer.defaults.set(savedShared[key], forKey: key)
        }
        try await super.tearDown()
    }

    func testMacServerAccountsOnlyIncludesWebDAVAndFTPAndKeepsTheSharedAccountList() {
        let accounts = ["dropbox", "onedrive", "webdav", "ftp"].map {
            CloudAccount(id: $0, displayName: $0, provider: $0)
        }
        let model = AppSettingsViewModel(loadCloudAccounts: { accounts })
        XCTAssertEqual(model.cloudAccounts, accounts)
        XCTAssertEqual(model.macServerAccounts.map(\.provider), ["webdav", "ftp"])
    }

    func testBackgroundDelayPersistsBeforeEffectAndReloadDoesNotReplayIt() {
        var observed: [SettingsService.MacBackgroundLockDelay] = []
        let model = AppSettingsViewModel(backgroundLockDelayDidChange: {
            observed.append(SettingsService.macBackgroundLockDelay)
        })
        XCTAssertEqual(model.macBackgroundLockDelay, .immediately)
        model.macBackgroundLockDelay = .fiveMinutes
        model.macBackgroundLockDelay = .fiveMinutes
        XCTAssertEqual(observed, [.fiveMinutes])
        XCTAssertEqual(AppSettingsViewModel().macBackgroundLockDelay, .fiveMinutes)
        SettingsService.macBackgroundLockDelay = .oneMinute
        model.reload()
        XCTAssertEqual(model.macBackgroundLockDelay, .oneMinute)
        XCTAssertEqual(observed, [.fiveMinutes])
    }

    func testTimeoutIsPersistedBeforeResettingTheLiveTimerAndUnchangedValuesDoNothing() {
        SettingsService.autoLockTimeout = .fiveMinutes
        var observedTimeouts: [SettingsService.AutoLockTimeout] = []
        let model = AppSettingsViewModel(resetInactivityTimer: {
            observedTimeouts.append(SettingsService.autoLockTimeout)
        })

        XCTAssertEqual(model.autoLockTimeout, .fiveMinutes)
        model.autoLockTimeout = .oneMinute
        model.autoLockTimeout = .oneMinute

        XCTAssertEqual(observedTimeouts, [.oneMinute])
    }

    func testQuickAutoFillTransitionsPersistBeforeEffectsAndExplicitClearDoesNotRepublish() {
        SettingsService.quickAutoFillEnabled = false
        var refreshedValues: [Bool] = []
        var clearedValues: [Bool] = []
        let model = AppSettingsViewModel(
            refreshCredentials: { refreshedValues.append(SettingsService.quickAutoFillEnabled) },
            clearCredentialStore: { clearedValues.append(SettingsService.quickAutoFillEnabled) }
        )

        model.quickAutoFillEnabled = true
        model.quickAutoFillEnabled = true
        model.clearAutoFillEntries()
        model.quickAutoFillEnabled = false
        model.quickAutoFillEnabled = false

        XCTAssertEqual(refreshedValues, [true])
        XCTAssertEqual(clearedValues, [true, false])
        XCTAssertFalse(SettingsService.quickAutoFillEnabled)
    }

    func testReloadReflectsExternalChangesWithoutReplayingSecurityOrAutoFillEffects() {
        var effects = 0
        var accounts: [CloudAccount] = []
        let model = AppSettingsViewModel(
            resetInactivityTimer: { effects += 1 },
            refreshCredentials: { effects += 1 },
            sortOrderChanged: { _ in effects += 1 },
            sortDirectionChanged: { _ in effects += 1 },
            passwordStrengthInListsChanged: { _ in effects += 1 },
            clearCredentialStore: { effects += 1 },
            capturePolicyDidChange: { effects += 1 },
            authenticationGracePeriodDidChange: { effects += 1 },
            quickUnlockPasswordIntervalDidChange: { effects += 1 },
            loadCloudAccounts: { accounts }
        )
        SettingsService.autoLockTimeout = .oneMinute
        SettingsService.authenticationGracePeriod = .oneMinute
        SettingsService.quickUnlockPasswordInterval = .always
        SettingsService.quickAutoFillEnabled = !model.quickAutoFillEnabled
        SettingsService.blockScreenCapture = !model.blockScreenCapture
        SettingsService.appearanceMode = .dark
        DatabaseViewModel.persistSortOrder(.modifiedDate)
        DatabaseViewModel.persistSortAscending(false)
        SettingsService.showPasswordStrengthInLists = true
        SettingsService.hideKeyFileName = true
        SettingsService.hideInactiveWindows = false
        accounts = [CloudAccount(id: "account", displayName: "Account", provider: "dropbox")]

        model.reload()

        XCTAssertEqual(model.autoLockTimeout, .oneMinute)
        XCTAssertEqual(model.authenticationGracePeriod, .oneMinute)
        XCTAssertEqual(model.quickUnlockPasswordInterval, .always)
        XCTAssertEqual(model.quickAutoFillEnabled, SettingsService.quickAutoFillEnabled)
        XCTAssertEqual(model.blockScreenCapture, SettingsService.blockScreenCapture)
        XCTAssertEqual(model.appearanceMode, .dark)
        XCTAssertEqual(model.sortOrder, .modifiedDate)
        XCTAssertFalse(model.sortAscending)
        XCTAssertTrue(model.showPasswordStrengthInLists)
        XCTAssertTrue(model.hideKeyFileName)
        XCTAssertFalse(model.hideInactiveWindows)
        XCTAssertEqual(model.cloudAccounts, accounts)
        XCTAssertEqual(effects, 0)
    }

    func testHideInactiveWindowsIsOnUntilTurnedOffAndLeavesCaptureBlockingAlone() {
        let model = AppSettingsViewModel()
        XCTAssertTrue(model.hideInactiveWindows)

        model.hideInactiveWindows = false

        XCTAssertFalse(SettingsService.hideInactiveWindows)
        XCTAssertFalse(AppSettingsViewModel().hideInactiveWindows)
        XCTAssertTrue(SettingsService.blockScreenCapture)
    }

    func testCapturePolicyPersistsBeforeLiveNotification() {
        var observedPolicies: [Bool] = []
        let model = AppSettingsViewModel(capturePolicyDidChange: {
            observedPolicies.append(SettingsService.blockScreenCapture)
        })
        let newValue = !model.blockScreenCapture

        model.blockScreenCapture = newValue
        model.blockScreenCapture = newValue

        XCTAssertEqual(observedPolicies, [newValue])
    }

    func testCapturePolicyChangeTellsTheLiveScreenProtection() {
        let model = AppSettingsViewModel()
        let notified = expectation(forNotification: ScreenProtectionService.captureBlockingDidChangeNotification, object: nil)
        notified.expectedFulfillmentCount = 2

        // Toggled back so the test host's live service ends where it started.
        model.blockScreenCapture.toggle()
        model.blockScreenCapture.toggle()

        wait(for: [notified], timeout: 1)
    }

    func testGracePeriodPersistsBeforeTellingTheLiveGatesAndUnchangedValuesDoNothing() {
        var observedPeriods: [SettingsService.AuthenticationGracePeriod] = []
        let model = AppSettingsViewModel(authenticationGracePeriodDidChange: {
            observedPeriods.append(SettingsService.authenticationGracePeriod)
        })

        model.authenticationGracePeriod = .oneMinute
        model.authenticationGracePeriod = .oneMinute
        model.authenticationGracePeriod = .alwaysAsk

        XCTAssertEqual(observedPeriods, [.oneMinute, .alwaysAsk])
    }

    /// The picker shows the period in force when the user never chose one,
    /// and opening Settings stores nothing.
    func testUnsetGracePeriodShowsThePlatformDefaultWithoutStoringIt() {
        let model = AppSettingsViewModel()

        #if os(macOS)
        XCTAssertEqual(model.authenticationGracePeriod, .never)
        #else
        XCTAssertEqual(model.authenticationGracePeriod, .alwaysAsk)
        #endif
        XCTAssertNil(UserDefaults.standard.object(forKey: "KeeForge.authenticationGracePeriod"))
    }

    /// Saved keys that a stricter interval makes due must go when the setting
    /// changes, not at their next use.
    func testPasswordIntervalPersistsBeforeExpiringDueKeys() {
        SettingsService.quickUnlockPasswordInterval = .fourteenDays
        var observedIntervals: [SettingsService.QuickUnlockPasswordInterval] = []
        let model = AppSettingsViewModel(quickUnlockPasswordIntervalDidChange: {
            observedIntervals.append(SettingsService.quickUnlockPasswordInterval)
        })

        model.quickUnlockPasswordInterval = .always
        model.quickUnlockPasswordInterval = .always
        model.quickUnlockPasswordInterval = .thirtyDays

        XCTAssertEqual(observedIntervals, [.always, .thirtyDays])
    }

    func testSortPreferencesPersistBeforeUpdatingTheOpenSession() {
        var observedOrders: [DatabaseViewModel.SortOrder] = []
        var observedDirections: [Bool] = []
        let model = AppSettingsViewModel(
            sortOrderChanged: { order in
                XCTAssertEqual(DatabaseViewModel.savedSortOrder(), order)
                observedOrders.append(order)
            },
            sortDirectionChanged: { ascending in
                XCTAssertEqual(DatabaseViewModel.savedSortAscending(), ascending)
                observedDirections.append(ascending)
            }
        )

        model.sortOrder = .createdDate
        model.sortAscending = false
        model.sortOrder = .databaseOrder

        XCTAssertEqual(observedOrders, [.createdDate, .databaseOrder])
        XCTAssertEqual(observedDirections, [false])
    }

    func testConnectingAnotherStoreAndDisconnectingStopsUpdatingThePreviousSessions() {
        let reference = DatabaseReference(
            id: UUID(), nickname: nil, filename: "settings-test.kdbx", bookmarkData: nil,
            keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false,
            lastOpenedAt: nil, addedAt: Date(), colorTag: nil, legacyKeychainFilename: nil
        )
        let first = DatabaseViewModel(databaseReference: reference)
        let second = DatabaseViewModel(databaseReference: reference)
        let firstStore = DatabaseSessionStore()
        firstStore.adopt(first)
        let secondStore = DatabaseSessionStore()
        secondStore.adopt(second)
        let model = AppSettingsViewModel()
        model.connect(to: firstStore)
        model.sortOrder = .createdDate
        XCTAssertEqual(first.sortOrder, .createdDate)

        model.connect(to: secondStore)
        model.sortOrder = .modifiedDate
        model.sortAscending = false
        XCTAssertEqual(first.sortOrder, .createdDate)
        XCTAssertTrue(first.sortAscending)
        XCTAssertEqual(second.sortOrder, .modifiedDate)
        XCTAssertFalse(second.sortAscending)

        model.connect(to: nil)
        model.sortOrder = .title
        XCTAssertEqual(second.sortOrder, .modifiedDate)
        XCTAssertEqual(DatabaseViewModel.savedSortOrder(), .title)
    }

    func testPasswordStrengthInListsIsOffByDefaultAndReachesEverySessionAfterPersisting() {
        XCTAssertFalse(SettingsService.showPasswordStrengthInLists)
        func reference() -> DatabaseReference {
            DatabaseReference(
                id: UUID(), nickname: nil, filename: "settings-test.kdbx", bookmarkData: nil,
                keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false,
                lastOpenedAt: nil, addedAt: Date(), colorTag: nil, legacyKeychainFilename: nil
            )
        }
        let sessions = [DatabaseViewModel(databaseReference: reference()), DatabaseViewModel(databaseReference: reference())]
        let store = DatabaseSessionStore()
        for session in sessions { store.adopt(session) }
        let model = AppSettingsViewModel()
        model.connect(to: store)
        XCTAssertFalse(model.showPasswordStrengthInLists)
        XCTAssertEqual(sessions.map(\.showsPasswordStrengthInLists), [false, false])

        model.showPasswordStrengthInLists = true
        XCTAssertTrue(SettingsService.showPasswordStrengthInLists)
        XCTAssertEqual(sessions.map(\.showsPasswordStrengthInLists), [true, true])
        XCTAssertTrue(DatabaseViewModel(databaseReference: reference()).showsPasswordStrengthInLists,
                      "A session opened later starts from the stored choice")

        model.showPasswordStrengthInLists = false
        XCTAssertFalse(SettingsService.showPasswordStrengthInLists)
        XCTAssertEqual(sessions.map(\.showsPasswordStrengthInLists), [false, false])
    }

    func testHideKeyFileNameIsOffByDefaultAndPersistsOnlyForThisApp() {
        let model = AppSettingsViewModel()
        XCTAssertFalse(model.hideKeyFileName)

        model.hideKeyFileName = true
        XCTAssertTrue(SettingsService.hideKeyFileName)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: SettingsService.hideKeyFileNameDefaultsKey))
        #if os(iOS)
        XCTAssertNil(AppGroupContainer.defaults.object(forKey: SettingsService.hideKeyFileNameDefaultsKey))
        #endif

        model.hideKeyFileName = false
        XCTAssertFalse(SettingsService.hideKeyFileName)
    }

    func testSettingsEffectsReachEverySessionOpenedAfterConnecting() async throws {
        SettingsService.autoLockTimeout = .fiveMinutes
        let store = DatabaseSessionStore()
        defer { for session in store.openSessions { session.lock() } }
        let model = AppSettingsViewModel()
        model.connect(to: store)
        let now = Date(timeIntervalSince1970: 1_000)
        for _ in 0..<2 {
            let reference = try TestDatabaseSupport.makeReference(
                for: KDBXTestFixture.test.url(in: Bundle(for: Self.self)),
                autoFillEnabled: false
            )
            let session = DatabaseViewModel(
                databaseReference: reference,
                localReadKeyPersistOperation: { _, _, _ in false },
                storedKeyPresenceCheck: { _ in false },
                nowProvider: { now }
            )
            store.adopt(session)
            await session.unlock(password: KDBXTestFixture.test.password)
            XCTAssertEqual(session.state, .unlocked)
            XCTAssertEqual(session.inactivityDeadline, Date(timeIntervalSince1970: 1_300))
        }
        store.activeSessionID = store.openSessions.last?.databaseReference.id

        XCTAssertTrue(model.searchProtectedFields, "Search Protected Fields is on by default")
        model.autoLockTimeout = .thirtySeconds
        model.sortOrder = .createdDate
        model.sortAscending = false
        model.searchProtectedFields = false

        XCTAssertEqual(store.openSessions.count, 2)
        for session in store.openSessions {
            XCTAssertEqual(session.inactivityDeadline, Date(timeIntervalSince1970: 1_030))
            XCTAssertEqual(session.sortOrder, .createdDate)
            XCTAssertFalse(session.sortAscending)
            XCTAssertFalse(session.searchesProtectedFields)
        }
        XCTAssertFalse(AppSettingsViewModel().searchProtectedFields, "The choice persists")
    }

    func testDisplayPrivacyAndExtensionPreferencesPersistWithoutAView() {
        let model = AppSettingsViewModel()
        model.lockOnBackground = false
        model.clipboardTimeout = .tenSeconds
        model.autoUnlockWithFaceID = true
        model.showWebsiteIcons = true
        model.showDatabaseUsageStats = false
        model.showWhatsNewAfterUpdates = false
        model.appearanceMode = .dark
        model.appAccentColor = .init(red: 0.25, green: 0.5, blue: 0.75)
        model.autoFillCopyTOTP = !model.autoFillCopyTOTP
        model.macLockPolicy = .appDeactivates

        let reopened = AppSettingsViewModel()
        XCTAssertFalse(reopened.lockOnBackground)
        XCTAssertEqual(reopened.clipboardTimeout, .tenSeconds)
        XCTAssertTrue(reopened.autoUnlockWithFaceID)
        XCTAssertTrue(reopened.showWebsiteIcons)
        XCTAssertFalse(reopened.showDatabaseUsageStats)
        XCTAssertFalse(reopened.showWhatsNewAfterUpdates)
        XCTAssertEqual(reopened.appearanceMode, .dark)
        XCTAssertEqual(reopened.appAccentColor, model.appAccentColor)
        XCTAssertEqual(reopened.autoFillCopyTOTP, model.autoFillCopyTOTP)
        XCTAssertEqual(reopened.macLockPolicy, .appDeactivates)
        model.appAccentColor = nil
        XCTAssertNil(SettingsService.appAccentColor)
    }

    func testSignOutReloadsAccountsAfterTheProviderFinishesAndCacheClearIsExplicit() {
        let account = CloudAccount(id: "account", displayName: "Account", provider: "dropbox")
        var accounts = [account]
        var signedOut: [CloudAccount] = []
        var cacheClears = 0
        let model = AppSettingsViewModel(
            clearFaviconCache: { cacheClears += 1 },
            loadCloudAccounts: { accounts },
            signOut: { signedOut.append($0); accounts = [] }
        )

        model.showWebsiteIcons = true
        XCTAssertEqual(cacheClears, 0)
        model.clearFaviconCache()
        model.signOut(account)

        XCTAssertEqual(cacheClears, 1)
        XCTAssertEqual(signedOut, [account])
        XCTAssertTrue(model.cloudAccounts.isEmpty)
    }
}
