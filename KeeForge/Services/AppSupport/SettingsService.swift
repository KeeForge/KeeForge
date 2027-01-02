import Foundation
import os

enum SettingsService {
    // MARK: - Keys

    private enum Key {
        static let autoLockTimeout = "KeeForge.autoLockTimeout"
        static let lockOnBackground = "KeeForge.lockOnBackground"
        static let clipboardTimeout = "KeeForge.clipboardTimeout"
        static let authenticationGracePeriod = "KeeForge.authenticationGracePeriod"
        static let autoUnlockWithFaceID = "KeeForge.autoUnlockWithFaceID"
        static let quickUnlockPasswordInterval = "KeeForge.quickUnlockPasswordInterval"
        static let showWebsiteIcons = "KeeForge.showWebsiteIcons"
        static let searchProtectedFields = "KeeForge.searchProtectedFields"
        static let showDatabaseUsageStats = "KeeForge.showDatabaseUsageStats"
        static let showPasswordStrengthInLists = "KeeForge.showPasswordStrengthInLists"
        static let showWhatsNewAfterUpdates = "KeeForge.showWhatsNewAfterUpdates"
        static let quickAutoFillEnabled = "KeeForge.quickAutoFillEnabled"
        static let autoFillCopyTOTP = "KeeForge.autoFillCopyTOTP"
        static let appearanceMode = "KeeForge.appearanceMode"
        static let appAccentColor = "KeeForge.appAccentColor"
        static let hasTipped = "KeeForge.hasTipped"
        static let successfulAutoFillCount = "KeeForge.successfulAutoFillCount"
        static let macBackgroundLockDelay = "KeeForge.macBackgroundLockDelay"
        static let macLockPolicy = "KeeForge.macLockPolicy"
        static let blockScreenCapture = "KeeForge.blockScreenCapture"
        static let hideInactiveWindows = "KeeForge.hideInactiveWindows"
        static let hideKeyFileName = "KeeForge.hideKeyFileName"
        static let passwordGeneratorOptions = "KeeForge.passwordGeneratorOptions"
        static let macMenuBarQuickAccess = "KeeForge.macMenuBarQuickAccess"
        static let macQuickSearchShortcut = "KeeForge.macQuickSearchShortcut"
        static let browserBridgeEnabled = "KeeForge.browserBridgeEnabled"
        static let browserBridgePairings = "KeeForge.browserBridgePairings"
        static let macSSHAgentEnabled = "KeeForge.macSSHAgentEnabled"
        static let macSSHAgentSelectedEntryIDs = "KeeForge.macSSHAgentSelectedEntryIDs"
    }

    static let appearanceModeDefaultsKey = Key.appearanceMode
    static let appAccentColorDefaultsKey = Key.appAccentColor
    static let hideKeyFileNameDefaultsKey = Key.hideKeyFileName

    private static var sharedDefaults: UserDefaults {
        AppGroupContainer.defaults
    }

    // MARK: - Auto-Lock Timeout

    /// Mac has no Immediately: its windows stay on screen with no moment to
    /// lock at, and the Mac background-lock delay covers the strict case. A
    /// stored "Immediately" therefore fails to decode on Mac and reads as the
    /// Mac default.
    enum AutoLockTimeout: String, CaseIterable, Sendable {
        #if os(iOS)
        case immediately = "Immediately"
        #endif
        case thirtySeconds = "30 Seconds"
        case oneMinute = "1 Minute"
        case fiveMinutes = "5 Minutes"
        case never = "Never"

        #if os(iOS)
        static let defaultValue = AutoLockTimeout.immediately
        #else
        static let defaultValue = AutoLockTimeout.fiveMinutes
        #endif

        var seconds: TimeInterval? {
            switch self {
            #if os(iOS)
            case .immediately: 0
            #endif
            case .thirtySeconds: 30
            case .oneMinute: 60
            case .fiveMinutes: 300
            case .never: nil
            }
        }

        var title: String {
            switch self {
            #if os(iOS)
            case .immediately: String(localized: "Immediately")
            #endif
            case .thirtySeconds: String(localized: "30 Seconds")
            case .oneMinute: String(localized: "1 Minute")
            case .fiveMinutes: String(localized: "5 Minutes")
            case .never: String(localized: "Never")
            }
        }
    }

    // MARK: - Clipboard Timeout

    enum ClipboardTimeout: String, CaseIterable, Sendable {
        case tenSeconds = "10 Seconds"
        case thirtySeconds = "30 Seconds"
        case oneMinute = "1 Minute"
        case never = "Never"

        /// Nil for `.never`: the copy stays until a lock clears it or
        /// something else is copied.
        var seconds: TimeInterval? {
            switch self {
            case .tenSeconds: 10
            case .thirtySeconds: 30
            case .oneMinute: 60
            case .never: nil
            }
        }

        var title: String {
            switch self {
            case .tenSeconds: String(localized: "10 Seconds")
            case .thirtySeconds: String(localized: "30 Seconds")
            case .oneMinute: String(localized: "1 Minute")
            case .never: String(localized: "Never")
            }
        }
    }

    // MARK: - Authentication Grace Period

    /// How long after an unlock or a device-owner authentication a protected
    /// value can be revealed or copied without another prompt.
    enum AuthenticationGracePeriod: String, CaseIterable, Sendable {
        case alwaysAsk
        case thirtySeconds
        case oneMinute
        case fiveMinutes
        case never

        /// Used until the user picks a period.
        #if os(macOS)
        static let defaultValue = AuthenticationGracePeriod.never
        #else
        static let defaultValue = AuthenticationGracePeriod.alwaysAsk
        #endif

        /// How long a grant lasts. Always Ask's lasts no time at all; Never
        /// Ask's has no time limit and ends only when the session ends it.
        var duration: Duration? {
            switch self {
            case .alwaysAsk: .zero
            case .thirtySeconds: .seconds(30)
            case .oneMinute: .seconds(60)
            case .fiveMinutes: .seconds(300)
            case .never: nil
            }
        }

        var title: String {
            switch self {
            case .alwaysAsk: String(localized: "Always Ask")
            case .thirtySeconds: String(localized: "30 Seconds")
            case .oneMinute: String(localized: "1 Minute")
            case .fiveMinutes: String(localized: "5 Minutes")
            case .never: String(localized: "Never Ask")
            }
        }
    }

    // MARK: - Quick Unlock Password Interval

    /// How long quick unlock keeps working after the master key was last
    /// entered for a database. `QuickUnlockKeychain` enforces it; `.always`
    /// keeps no unlock key at all.
    enum QuickUnlockPasswordInterval: String, CaseIterable, Sendable {
        case always
        case fourteenDays
        case thirtyDays
        case never

        var duration: TimeInterval? {
            switch self {
            case .always: 0
            case .fourteenDays: 14 * 24 * 60 * 60
            case .thirtyDays: 30 * 24 * 60 * 60
            case .never: nil
            }
        }

        var title: String {
            switch self {
            case .always: String(localized: "Always")
            case .fourteenDays: String(localized: "Every 14 Days")
            case .thirtyDays: String(localized: "Every 30 Days")
            case .never: String(localized: "Never")
            }
        }
    }

    // MARK: - macOS Lock Policy
    //
    // macOS has no single "backgrounded" moment to mirror iOS's lock-on-
    // background — apps deactivate constantly during window switching — so the
    // default maps to the deterministic "user walked away" events
    // `MacLockMonitor` observes: screen lock, screensaver, sleep, and
    // fast-user-switch resign.

    enum MacLockPolicy: String, CaseIterable, Sendable {
        case screenLockOrSleep = "screenLockOrSleep"
        case appDeactivates = "appDeactivates"

        var title: String {
            switch self {
            case .screenLockOrSleep:
                return String(localized: "When the Screen Locks or Sleeps")
            case .appDeactivates:
                return String(localized: "When KeeForge Is Not the Active App")
            }
        }
    }

    static var macLockPolicy: MacLockPolicy {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.macLockPolicy) else {
                return .screenLockOrSleep
            }
            return MacLockPolicy(rawValue: raw) ?? .screenLockOrSleep
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Key.macLockPolicy)
        }
    }

    enum MacBackgroundLockDelay: Int, CaseIterable, Sendable {
        case immediately = 0, oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900

        var title: String {
            switch self {
            case .immediately: String(localized: "Immediately")
            case .oneMinute: String(localized: "1 Minute")
            case .fiveMinutes: String(localized: "5 Minutes")
            case .fifteenMinutes: String(localized: "15 Minutes")
            }
        }
    }

    static var macBackgroundLockDelay: MacBackgroundLockDelay {
        get { MacBackgroundLockDelay(rawValue: UserDefaults.standard.integer(forKey: Key.macBackgroundLockDelay)) ?? .immediately }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Key.macBackgroundLockDelay) }
    }

    // MARK: - Appearance Mode

    enum AppearanceMode: String, CaseIterable, Sendable {
        case system = "system"
        case light = "light"
        case dark = "dark"

        var title: String {
            switch self {
            case .system:
                return String(localized: "System Default")
            case .light:
                return String(localized: "Light")
            case .dark:
                return String(localized: "Dark")
            }
        }
    }

    struct AppAccentColor: RawRepresentable, Equatable, Sendable {
        let red: UInt8
        let green: UInt8
        let blue: UInt8

        init(red: Double, green: Double, blue: Double) {
            self.red = Self.byte(from: red)
            self.green = Self.byte(from: green)
            self.blue = Self.byte(from: blue)
        }

        init?(rawValue: String) {
            guard rawValue.count == 6, let value = UInt32(rawValue, radix: 16) else {
                return nil
            }
            red = UInt8((value >> 16) & 0xFF)
            green = UInt8((value >> 8) & 0xFF)
            blue = UInt8(value & 0xFF)
        }

        var rawValue: String {
            String(format: "%02X%02X%02X", Int(red), Int(green), Int(blue))
        }

        var redComponent: Double { Double(red) / 255 }
        var greenComponent: Double { Double(green) / 255 }
        var blueComponent: Double { Double(blue) / 255 }

        private static func byte(from component: Double) -> UInt8 {
            UInt8((min(max(component, 0), 1) * 255).rounded())
        }
    }

    // MARK: - Accessors

    static var appearanceMode: AppearanceMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.appearanceMode) else {
                return .system
            }
            return AppearanceMode(rawValue: raw) ?? .system
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Key.appearanceMode)
        }
    }

    static var appAccentColor: AppAccentColor? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.appAccentColor) else {
                return nil
            }
            return AppAccentColor(rawValue: raw)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.rawValue, forKey: Key.appAccentColor)
            } else {
                UserDefaults.standard.removeObject(forKey: Key.appAccentColor)
            }
        }
    }

    static var autoLockTimeout: AutoLockTimeout {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.autoLockTimeout) else {
                return .defaultValue
            }
            return AutoLockTimeout(rawValue: raw) ?? .defaultValue
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Key.autoLockTimeout)
        }
    }

    static var authenticationGracePeriod: AuthenticationGracePeriod {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.authenticationGracePeriod) else {
                return .defaultValue
            }
            // An unreadable stored value fails closed rather than to the default.
            return AuthenticationGracePeriod(rawValue: raw) ?? .alwaysAsk
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Key.authenticationGracePeriod)
            authenticationGracePeriodWrites.withLock { $0 += 1 }
        }
    }

    /// How many times this process has written the grace period, so a
    /// `SecretAccessGate` can tell it missed a value in between.
    static var authenticationGracePeriodWriteCount: Int {
        authenticationGracePeriodWrites.withLock { $0 }
    }

    private static let authenticationGracePeriodWrites = OSAllocatedUnfairLock(initialState: 0)

    /// App Group-shared so the AutoFill extensions bound their own copies with
    /// the same timeout the app uses. The value used to live in the app-local
    /// standard defaults, so a read that finds nothing in the group container
    /// falls back to the legacy value and migrates it once — existing users
    /// keep the timeout they picked.
    static var clipboardTimeout: ClipboardTimeout {
        get {
            if let raw = sharedDefaults.string(forKey: Key.clipboardTimeout) {
                return ClipboardTimeout(rawValue: raw) ?? .thirtySeconds
            }
            guard let legacyRaw = UserDefaults.standard.string(forKey: Key.clipboardTimeout) else {
                return .thirtySeconds
            }
            sharedDefaults.set(legacyRaw, forKey: Key.clipboardTimeout)
            return ClipboardTimeout(rawValue: legacyRaw) ?? .thirtySeconds
        }
        set {
            sharedDefaults.set(newValue.rawValue, forKey: Key.clipboardTimeout)
        }
    }

    /// Opt-in: after AutoFill fills a password for an entry that also has a
    /// verification code, the current code is copied to the clipboard so it can
    /// be pasted into OTP fields iOS does not recognize. iOS only — see the
    /// gate in `CredentialProviderCoordinator.completeRequest(with:)`.
    static var autoFillCopyTOTP: Bool {
        get {
            sharedDefaults.bool(forKey: Key.autoFillCopyTOTP)
        }
        set {
            sharedDefaults.set(newValue, forKey: Key.autoFillCopyTOTP)
        }
    }

    static var lockOnBackground: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.lockOnBackground) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Key.lockOnBackground)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.lockOnBackground)
        }
    }

    static var autoUnlockWithFaceID: Bool {
        get {
            sharedDefaults.bool(forKey: Key.autoUnlockWithFaceID)
        }
        set {
            sharedDefaults.set(newValue, forKey: Key.autoUnlockWithFaceID)
        }
    }

    /// App Group-shared: AutoFill enforces the same interval.
    static var quickUnlockPasswordInterval: QuickUnlockPasswordInterval {
        get {
            guard let raw = sharedDefaults.string(forKey: Key.quickUnlockPasswordInterval) else {
                return .never
            }
            return QuickUnlockPasswordInterval(rawValue: raw) ?? .never
        }
        set {
            sharedDefaults.set(newValue.rawValue, forKey: Key.quickUnlockPasswordInterval)
        }
    }

    static var showWebsiteIcons: Bool {
        get {
            sharedDefaults.bool(forKey: Key.showWebsiteIcons)
        }
        set {
            sharedDefaults.set(newValue, forKey: Key.showWebsiteIcons)
        }
    }

    /// In-app search only; the AutoFill picker always searches protected fields.
    static var searchProtectedFields: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.searchProtectedFields) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Key.searchProtectedFields)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.searchProtectedFields)
        }
    }

    /// Display only: the name stays in the database list, and Database Details and the key-change screens show it.
    static var hideKeyFileName: Bool {
        get {
            UserDefaults.standard.bool(forKey: Key.hideKeyFileName)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.hideKeyFileName)
        }
    }

    static var showDatabaseUsageStats: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.showDatabaseUsageStats) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Key.showDatabaseUsageStats)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.showDatabaseUsageStats)
        }
    }

    /// Off unless chosen: a row's rating is shown without the reveal gate.
    static var showPasswordStrengthInLists: Bool {
        get {
            UserDefaults.standard.bool(forKey: Key.showPasswordStrengthInLists)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.showPasswordStrengthInLists)
        }
    }

    static var showWhatsNewAfterUpdates: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.showWhatsNewAfterUpdates) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Key.showWhatsNewAfterUpdates)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.showWhatsNewAfterUpdates)
        }
    }

    static var quickAutoFillEnabled: Bool {
        get {
            // Default to true — QuickType AutoFill should be on unless explicitly disabled
            if sharedDefaults.object(forKey: Key.quickAutoFillEnabled) == nil {
                return true
            }
            return sharedDefaults.bool(forKey: Key.quickAutoFillEnabled)
        }
        set {
            sharedDefaults.set(newValue, forKey: Key.quickAutoFillEnabled)
        }
    }

    static var hasTipped: Bool {
        get {
            UserDefaults.standard.bool(forKey: Key.hasTipped)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.hasTipped)
        }
    }

    // MARK: - AutoFill Usage

    /// Completed AutoFill fills, counted by the extensions in App Group
    /// defaults so the app's review prompt can see them.
    static var successfulAutoFillCount: Int {
        get {
            sharedDefaults.integer(forKey: Key.successfulAutoFillCount)
        }
        set {
            sharedDefaults.set(newValue, forKey: Key.successfulAutoFillCount)
        }
    }

    // MARK: - Password Generator Options
    //
    // App Group-shared so the generator the extensions reach for matches the
    // settings last chosen in the app's generator sheet.

    static var passwordGeneratorOptions: PasswordGenerator.Options {
        get {
            guard let data = sharedDefaults.data(forKey: Key.passwordGeneratorOptions),
                  let stored = try? JSONDecoder().decode(PasswordGenerator.Options.self, from: data)
            else {
                return PasswordGenerator.Options()
            }
            return stored
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            sharedDefaults.set(data, forKey: Key.passwordGeneratorOptions)
        }
    }

    // MARK: - Block Screen Capture
    //
    // macOS keeps windows out of capture; iOS covers the app while
    // `UIScreen.isCaptured`. App-local defaults, not the App Group — a
    // per-device UI preference, not extension state.

    static var blockScreenCapture: Bool {
        get {
            if UserDefaults.standard.object(forKey: Key.blockScreenCapture) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Key.blockScreenCapture)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.blockScreenCapture)
        }
    }

    // MARK: - Hide Inactive Windows (macOS)

    /// Whether the privacy cover goes over every window, rather than only
    /// Settings, while another app is in front.
    static var hideInactiveWindows: Bool {
        get { UserDefaults.standard.object(forKey: Key.hideInactiveWindows) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Key.hideInactiveWindows) }
    }

    // MARK: - macOS Menu Bar Quick Access
    //
    // App-local: the AutoFill extension has no menu bar item, and a shortcut
    // registered by the app means nothing to it.

    /// A global shortcut as the Carbon hot-key API takes it. AppKit-free so this
    /// file stays extension-safe; `MacGlobalHotKey.swift` owns the mapping from
    /// `NSEvent` and the display string.
    struct MacHotKey: Codable, Equatable, Sendable {
        /// Virtual key code (`kVK_*`), layout-independent.
        let keyCode: UInt32
        /// Carbon modifier mask (`cmdKey`, `optionKey`, `controlKey`, `shiftKey`).
        let carbonModifiers: UInt32
        /// What the key printed when it was recorded, for display only.
        let keyLabel: String
    }

    /// Off by default: a new menu bar item, and a surface that lists entry
    /// titles outside the main window, is the user's choice to add.
    static var macMenuBarQuickAccessEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Key.macMenuBarQuickAccess) }
        set { UserDefaults.standard.set(newValue, forKey: Key.macMenuBarQuickAccess) }
    }

    /// Unset by default, so KeeForge never claims a system-wide shortcut the
    /// user did not pick.
    static var macQuickSearchShortcut: MacHotKey? {
        get {
            guard let data = UserDefaults.standard.data(forKey: Key.macQuickSearchShortcut) else { return nil }
            return try? JSONDecoder().decode(MacHotKey.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: Key.macQuickSearchShortcut)
            } else {
                UserDefaults.standard.removeObject(forKey: Key.macQuickSearchShortcut)
            }
        }
    }

    // MARK: - SSH Agent (macOS)
    //
    // App-local: only the Mac app runs the agent, and which entries it serves
    // is a choice about this Mac, not something the database carries. The
    // store is a parameter so tests never touch the agent a developer set up.

    /// Off by default: serving keys to every SSH client the user runs is the
    /// user's choice to make.
    static func macSSHAgentEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: Key.macSSHAgentEnabled)
    }

    static func setMacSSHAgentEnabled(_ isEnabled: Bool, in defaults: UserDefaults) {
        defaults.set(isEnabled, forKey: Key.macSSHAgentEnabled)
    }

    /// Entry IDs the agent serves, keyed by `DatabaseReference.id`.
    static func macSSHAgentSelectedEntryIDs(in defaults: UserDefaults) -> [UUID: Set<UUID>] {
        guard let stored = defaults.dictionary(forKey: Key.macSSHAgentSelectedEntryIDs) else {
            return [:]
        }
        var selection: [UUID: Set<UUID>] = [:]
        for (databaseID, entryIDs) in stored {
            guard let databaseID = UUID(uuidString: databaseID), let entryIDs = entryIDs as? [String] else { continue }
            let parsed = Set(entryIDs.compactMap(UUID.init(uuidString:)))
            if parsed.isEmpty == false {
                selection[databaseID] = parsed
            }
        }
        return selection
    }

    static func setMacSSHAgentSelectedEntryIDs(_ selection: [UUID: Set<UUID>], in defaults: UserDefaults) {
        let stored = Dictionary(uniqueKeysWithValues: selection.map { databaseID, entryIDs in
            (databaseID.uuidString, entryIDs.map(\.uuidString).sorted())
        })
        if stored.isEmpty {
            defaults.removeObject(forKey: Key.macSSHAgentSelectedEntryIDs)
        } else {
            defaults.set(stored, forKey: Key.macSSHAgentSelectedEntryIDs)
        }
    }

    // MARK: - Browser Bridge (macOS)

    static func browserBridgeEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: Key.browserBridgeEnabled)
    }

    static func setBrowserBridgeEnabled(_ isEnabled: Bool, in defaults: UserDefaults) {
        defaults.set(isEnabled, forKey: Key.browserBridgeEnabled)
    }

    static func browserBridgePairings(in defaults: UserDefaults) -> Data? {
        defaults.data(forKey: Key.browserBridgePairings)
    }

    static func setBrowserBridgePairings(_ data: Data?, in defaults: UserDefaults) {
        if let data {
            defaults.set(data, forKey: Key.browserBridgePairings)
        } else {
            defaults.removeObject(forKey: Key.browserBridgePairings)
        }
    }
}
