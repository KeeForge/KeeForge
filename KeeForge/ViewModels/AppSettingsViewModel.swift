import Foundation
import Observation

@MainActor @Observable
final class AppSettingsViewModel {
    var autoLockTimeout = SettingsService.autoLockTimeout {
        didSet {
            guard !isReloading, oldValue != autoLockTimeout else { return }
            SettingsService.autoLockTimeout = autoLockTimeout
            resetInactivityTimer()
        }
    }
    var lockOnBackground = SettingsService.lockOnBackground {
        didSet {
            guard !isReloading, oldValue != lockOnBackground else { return }
            SettingsService.lockOnBackground = lockOnBackground
        }
    }
    var clipboardTimeout = SettingsService.clipboardTimeout {
        didSet {
            guard !isReloading, oldValue != clipboardTimeout else { return }
            SettingsService.clipboardTimeout = clipboardTimeout
        }
    }
    var authenticationGracePeriod = SettingsService.authenticationGracePeriod {
        didSet {
            guard !isReloading, oldValue != authenticationGracePeriod else { return }
            SettingsService.authenticationGracePeriod = authenticationGracePeriod
            authenticationGracePeriodDidChange()
        }
    }
    var quickUnlockPasswordInterval = SettingsService.quickUnlockPasswordInterval {
        didSet {
            guard !isReloading, oldValue != quickUnlockPasswordInterval else { return }
            SettingsService.quickUnlockPasswordInterval = quickUnlockPasswordInterval
            quickUnlockPasswordIntervalDidChange()
        }
    }
    var autoUnlockWithFaceID = SettingsService.autoUnlockWithFaceID {
        didSet {
            guard !isReloading, oldValue != autoUnlockWithFaceID else { return }
            SettingsService.autoUnlockWithFaceID = autoUnlockWithFaceID
        }
    }
    var searchProtectedFields = SettingsService.searchProtectedFields {
        didSet {
            guard !isReloading, oldValue != searchProtectedFields else { return }
            SettingsService.searchProtectedFields = searchProtectedFields
            searchProtectedFieldsChanged(searchProtectedFields)
        }
    }
    var showWebsiteIcons = SettingsService.showWebsiteIcons {
        didSet {
            guard !isReloading, oldValue != showWebsiteIcons else { return }
            SettingsService.showWebsiteIcons = showWebsiteIcons
        }
    }
    var showDatabaseUsageStats = SettingsService.showDatabaseUsageStats {
        didSet {
            guard !isReloading, oldValue != showDatabaseUsageStats else { return }
            SettingsService.showDatabaseUsageStats = showDatabaseUsageStats
        }
    }
    var showPasswordStrengthInLists = SettingsService.showPasswordStrengthInLists {
        didSet {
            guard !isReloading, oldValue != showPasswordStrengthInLists else { return }
            SettingsService.showPasswordStrengthInLists = showPasswordStrengthInLists
            passwordStrengthInListsChanged(showPasswordStrengthInLists)
        }
    }
    var showWhatsNewAfterUpdates = SettingsService.showWhatsNewAfterUpdates {
        didSet {
            guard !isReloading, oldValue != showWhatsNewAfterUpdates else { return }
            SettingsService.showWhatsNewAfterUpdates = showWhatsNewAfterUpdates
        }
    }
    var appearanceMode = SettingsService.appearanceMode {
        didSet {
            guard !isReloading, oldValue != appearanceMode else { return }
            SettingsService.appearanceMode = appearanceMode
        }
    }
    var appAccentColor = SettingsService.appAccentColor {
        didSet {
            guard !isReloading, oldValue != appAccentColor else { return }
            SettingsService.appAccentColor = appAccentColor
        }
    }
    var quickAutoFillEnabled = SettingsService.quickAutoFillEnabled {
        didSet {
            guard !isReloading, oldValue != quickAutoFillEnabled else { return }
            SettingsService.quickAutoFillEnabled = quickAutoFillEnabled
            if quickAutoFillEnabled {
                refreshCredentials()
            } else {
                clearCredentialStore()
            }
        }
    }
    var autoFillCopyTOTP = SettingsService.autoFillCopyTOTP {
        didSet {
            guard !isReloading, oldValue != autoFillCopyTOTP else { return }
            SettingsService.autoFillCopyTOTP = autoFillCopyTOTP
        }
    }
    var sortOrder = DatabaseViewModel.savedSortOrder() {
        didSet {
            guard !isReloading, oldValue != sortOrder else { return }
            DatabaseViewModel.persistSortOrder(sortOrder)
            sortOrderChanged(sortOrder)
        }
    }
    var sortAscending = DatabaseViewModel.savedSortAscending() {
        didSet {
            guard !isReloading, oldValue != sortAscending else { return }
            DatabaseViewModel.persistSortAscending(sortAscending)
            sortDirectionChanged(sortAscending)
        }
    }
    var macLockPolicy = SettingsService.macLockPolicy {
        didSet {
            guard !isReloading, oldValue != macLockPolicy else { return }
            SettingsService.macLockPolicy = macLockPolicy
        }
    }
    var macBackgroundLockDelay = SettingsService.macBackgroundLockDelay {
        didSet {
            guard !isReloading, oldValue != macBackgroundLockDelay else { return }
            SettingsService.macBackgroundLockDelay = macBackgroundLockDelay
            backgroundLockDelayDidChange()
        }
    }
    var blockScreenCapture = SettingsService.blockScreenCapture {
        didSet {
            guard !isReloading, oldValue != blockScreenCapture else { return }
            SettingsService.blockScreenCapture = blockScreenCapture
            capturePolicyDidChange()
        }
    }
    var hideInactiveWindows = SettingsService.hideInactiveWindows {
        didSet {
            guard !isReloading, oldValue != hideInactiveWindows else { return }
            SettingsService.hideInactiveWindows = hideInactiveWindows
        }
    }
    var hideKeyFileName = SettingsService.hideKeyFileName {
        didSet {
            guard !isReloading, oldValue != hideKeyFileName else { return }
            SettingsService.hideKeyFileName = hideKeyFileName
        }
    }
    private(set) var cloudAccounts: [CloudAccount] = []
    var macServerAccounts: [CloudAccount] {
        cloudAccounts.filter { $0.providerKind == .webDAV || $0.providerKind == .ftp }
    }

    @ObservationIgnored private var isReloading = false
    @ObservationIgnored private var resetInactivityTimer: () -> Void
    @ObservationIgnored private var refreshCredentials: () -> Void
    @ObservationIgnored private var sortOrderChanged: (DatabaseViewModel.SortOrder) -> Void
    @ObservationIgnored private var sortDirectionChanged: (Bool) -> Void
    @ObservationIgnored private var passwordStrengthInListsChanged: (Bool) -> Void
    @ObservationIgnored private var searchProtectedFieldsChanged: (Bool) -> Void
    @ObservationIgnored private let clearCredentialStore: () -> Void
    @ObservationIgnored private let clearFaviconCacheOperation: () -> Void
    @ObservationIgnored private let capturePolicyDidChange: () -> Void
    @ObservationIgnored private let authenticationGracePeriodDidChange: () -> Void
    @ObservationIgnored private let quickUnlockPasswordIntervalDidChange: () -> Void
    @ObservationIgnored private let backgroundLockDelayDidChange: () -> Void
    @ObservationIgnored private let loadCloudAccounts: () -> [CloudAccount]
    @ObservationIgnored private let signOutOperation: (CloudAccount) -> Void

    init(
        resetInactivityTimer: @escaping () -> Void = {},
        refreshCredentials: @escaping () -> Void = {},
        sortOrderChanged: @escaping (DatabaseViewModel.SortOrder) -> Void = { _ in },
        sortDirectionChanged: @escaping (Bool) -> Void = { _ in },
        passwordStrengthInListsChanged: @escaping (Bool) -> Void = { _ in },
        searchProtectedFieldsChanged: @escaping (Bool) -> Void = { _ in },
        clearCredentialStore: @escaping () -> Void = { CredentialIdentityStoreManager.clearStore() },
        clearFaviconCache: @escaping () -> Void = { FaviconService.clearCache() },
        capturePolicyDidChange: @escaping () -> Void = {
            NotificationCenter.default.post(
                name: ScreenProtectionService.captureBlockingDidChangeNotification,
                object: nil
            )
        },
        authenticationGracePeriodDidChange: @escaping () -> Void = {
            // Open sessions drop or shorten the grace period they already
            // granted, so selecting the old period again cannot bring it back.
            SecretAccessGate.gracePeriodSettingDidChange()
        },
        quickUnlockPasswordIntervalDidChange: @escaping () -> Void = {
            QuickUnlockKeychain.expireDueKeys()
        },
        backgroundLockDelayDidChange: @escaping () -> Void = {
            #if os(macOS)
            NotificationCenter.default.post(name: MacLockMonitor.backgroundDelayDidChangeNotification, object: nil)
            #endif
        },
        loadCloudAccounts: @escaping () -> [CloudAccount] = { CloudAccountStore.accounts },
        signOut: @escaping (CloudAccount) -> Void = {
            CloudProviderRegistry.provider(for: $0.provider)?.signOut(accountId: $0.id)
        }
    ) {
        self.resetInactivityTimer = resetInactivityTimer
        self.refreshCredentials = refreshCredentials
        self.sortOrderChanged = sortOrderChanged
        self.sortDirectionChanged = sortDirectionChanged
        self.passwordStrengthInListsChanged = passwordStrengthInListsChanged
        self.searchProtectedFieldsChanged = searchProtectedFieldsChanged
        self.clearCredentialStore = clearCredentialStore
        self.clearFaviconCacheOperation = clearFaviconCache
        self.capturePolicyDidChange = capturePolicyDidChange
        self.authenticationGracePeriodDidChange = authenticationGracePeriodDidChange
        self.quickUnlockPasswordIntervalDidChange = quickUnlockPasswordIntervalDidChange
        self.backgroundLockDelayDidChange = backgroundLockDelayDidChange
        self.loadCloudAccounts = loadCloudAccounts
        self.signOutOperation = signOut
        cloudAccounts = loadCloudAccounts()
    }

    func connect(to store: DatabaseSessionStore?) {
        resetInactivityTimer = { [weak store] in store?.resetInactivityTimers() }
        refreshCredentials = { [weak store] in store?.refreshCredentials() }
        sortOrderChanged = { [weak store] in store?.setSortOrder($0) }
        sortDirectionChanged = { [weak store] in store?.setSortAscending($0) }
        passwordStrengthInListsChanged = { [weak store] in store?.setShowsPasswordStrengthInLists($0) }
        searchProtectedFieldsChanged = { [weak store] in store?.setSearchesProtectedFields($0) }
    }

    func reload() {
        // Opening Settings reflects external changes without replaying user actions.
        isReloading = true
        defer { isReloading = false }
        autoLockTimeout = SettingsService.autoLockTimeout
        lockOnBackground = SettingsService.lockOnBackground
        clipboardTimeout = SettingsService.clipboardTimeout
        authenticationGracePeriod = SettingsService.authenticationGracePeriod
        quickUnlockPasswordInterval = SettingsService.quickUnlockPasswordInterval
        autoUnlockWithFaceID = SettingsService.autoUnlockWithFaceID
        searchProtectedFields = SettingsService.searchProtectedFields
        showWebsiteIcons = SettingsService.showWebsiteIcons
        showDatabaseUsageStats = SettingsService.showDatabaseUsageStats
        showPasswordStrengthInLists = SettingsService.showPasswordStrengthInLists
        showWhatsNewAfterUpdates = SettingsService.showWhatsNewAfterUpdates
        appearanceMode = SettingsService.appearanceMode
        appAccentColor = SettingsService.appAccentColor
        quickAutoFillEnabled = SettingsService.quickAutoFillEnabled
        autoFillCopyTOTP = SettingsService.autoFillCopyTOTP
        sortOrder = DatabaseViewModel.savedSortOrder()
        sortAscending = DatabaseViewModel.savedSortAscending()
        macBackgroundLockDelay = SettingsService.macBackgroundLockDelay
        macLockPolicy = SettingsService.macLockPolicy
        blockScreenCapture = SettingsService.blockScreenCapture
        hideInactiveWindows = SettingsService.hideInactiveWindows
        hideKeyFileName = SettingsService.hideKeyFileName
        cloudAccounts = loadCloudAccounts()
    }

    func clearAutoFillEntries() {
        clearCredentialStore()
    }

    func clearFaviconCache() {
        clearFaviconCacheOperation()
    }

    func signOut(_ account: CloudAccount) {
        signOutOperation(account)
        cloudAccounts = loadCloudAccounts()
    }
}
