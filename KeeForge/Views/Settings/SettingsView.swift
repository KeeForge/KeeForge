import SwiftUI

#if os(iOS)
struct SettingsView: View {
    var viewModel: DatabaseViewModel? = nil
    /// The app's shared `DatabaseListViewModel` — the instance whose
    /// `autoFillEnabledRefreshHandler` KeeForgeApp installed, so the
    /// per-database AutoFill toggles hit that hook.
    let listViewModel: DatabaseListViewModel
    @Environment(DatabaseSessionStore.self) private var sessionStore: DatabaseSessionStore?
    @Environment(\.dismiss) private var dismiss

    @State private var settings = AppSettingsViewModel()
    @State private var feedbackContext: FeedbackComposerContext?
    @State private var biometricType = BiometricService.availableType

    var body: some View {
        Group {
            iosSettingsLayout
        }
        .tint(resolvedAppAccentColor)
        .preferredColorScheme(preferredColorScheme)
        .onAppear {
            settings.connect(to: sessionStore)
            settings.reload()
        }
        .sheet(item: $feedbackContext) { context in
            FeedbackComposerView(context: context)
        }
    }

    private var iosSettingsLayout: some View {
        NavigationStack {
            Form {
                settingsNavigationSection
                feedbackSection
                SupportKeeForgeSection()
                aboutNavigationSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                await listViewModel.refreshAutoFillStatus()
            }
        }
    }

    private var preferredColorScheme: ColorScheme? {
        switch settings.appearanceMode {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }

    private var resolvedAppAccentColor: Color {
        settings.appAccentColor?.color ?? Color("AccentColor")
    }

    private var settingsNavigationSection: some View {
        @Bindable var settings = settings
        return Section {
            NavigationLink {
                SecuritySettingsView(
                    autoLockTimeout: $settings.autoLockTimeout,
                    lockOnBackground: $settings.lockOnBackground,
                    authenticationGracePeriod: $settings.authenticationGracePeriod,
                    quickUnlockPasswordInterval: $settings.quickUnlockPasswordInterval,
                    autoUnlockWithFaceID: $settings.autoUnlockWithFaceID,
                    biometricType: biometricType
                )
            } label: {
                SettingsSummaryRow(
                    title: "Security",
                    systemImage: "lock.shield",
                    summary: AppSettingsSummary.security(
                        autoUnlockBiometric: autoUnlockBiometric,
                        autoLockTimeout: settings.autoLockTimeout,
                        lockOnBackground: settings.lockOnBackground
                    )
                )
            }
            .accessibilityIdentifier("settings.security.link")

            NavigationLink {
                PrivacySettingsView(
                    clipboardTimeout: $settings.clipboardTimeout,
                    blockScreenCapture: $settings.blockScreenCapture,
                    hideKeyFileName: $settings.hideKeyFileName,
                    searchProtectedFields: $settings.searchProtectedFields
                )
            } label: {
                SettingsSummaryRow(
                    title: "Privacy",
                    systemImage: "hand.raised",
                    summary: AppSettingsSummary.privacy(clipboardTimeout: settings.clipboardTimeout)
                )
            }
            .accessibilityIdentifier("settings.privacy.link")

            NavigationLink {
                AutoFillSettingsView(
                    quickAutoFillEnabled: $settings.quickAutoFillEnabled,
                    autoFillCopyTOTP: $settings.autoFillCopyTOTP,
                    listViewModel: listViewModel,
                    clearEntries: settings.clearAutoFillEntries
                )
            } label: {
                SettingsSummaryRow(
                    title: "AutoFill",
                    systemImage: "text.cursor",
                    summary: AppSettingsSummary.autoFill(
                        isProviderEnabled: listViewModel.isAutoFillProviderEnabled,
                        databases: listViewModel.databases
                    )
                )
            }
            .accessibilityIdentifier("settings.autofill.link")

            NavigationLink {
                DisplaySettingsView(
                    showWebsiteIcons: $settings.showWebsiteIcons,
                    showDatabaseUsageStats: $settings.showDatabaseUsageStats,
                    showPasswordStrengthInLists: $settings.showPasswordStrengthInLists,
                    showWhatsNewAfterUpdates: $settings.showWhatsNewAfterUpdates,
                    appearanceMode: $settings.appearanceMode,
                    appAccentColor: $settings.appAccentColor,
                    sortOrder: $settings.sortOrder,
                    sortAscending: $settings.sortAscending,
                    clearFaviconCache: settings.clearFaviconCache
                )
            } label: {
                SettingsSummaryRow(
                    title: "Display",
                    systemImage: "eye",
                    summary: AppSettingsSummary.display(
                        appearanceMode: settings.appearanceMode,
                        showWebsiteIcons: settings.showWebsiteIcons
                    )
                )
            }
            .accessibilityIdentifier("settings.display.link")

            NavigationLink {
                CloudAccountsSettingsView(settings: settings)
                    .navigationTitle("Cloud Accounts")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                SettingsSummaryRow(
                    title: "Cloud Accounts",
                    systemImage: "cloud",
                    summary: AppSettingsSummary.cloudAccounts(settings.cloudAccounts)
                )
            }
            .accessibilityIdentifier("settings.cloud.link")
        }
    }

    /// The biometric the Security row names: only the one that actually
    /// unlocks on its own, so the row never claims a switch that is off.
    private var autoUnlockBiometric: BiometricService.BiometricType {
        guard BiometricAutoUnlockPolicy.allowsAutomaticUnlock, settings.autoUnlockWithFaceID else { return .none }
        return biometricType
    }

    private var aboutNavigationSection: some View {
        Section {
            NavigationLink {
                AboutSettingsView()
            } label: {
                LabeledContent {
                    Text(AppVersion.short)
                } label: {
                    Label("About", systemImage: "info.circle")
                }
            }
            .accessibilityIdentifier("settings.about.link")
        }
    }

    private var feedbackSection: some View {
        Section {
            Button {
                feedbackContext = .general
            } label: {
                Label("Send Feedback", systemImage: "paperplane")
            }
            .accessibilityIdentifier("settings.send-feedback")
        } header: {
            Text("Support")
        }
    }

}

struct SecuritySettingsView: View {
    @Binding var autoLockTimeout: SettingsService.AutoLockTimeout
    @Binding var lockOnBackground: Bool
    @Binding var authenticationGracePeriod: SettingsService.AuthenticationGracePeriod
    @Binding var quickUnlockPasswordInterval: SettingsService.QuickUnlockPasswordInterval
    @Binding var autoUnlockWithFaceID: Bool
    let biometricType: BiometricService.BiometricType

    var body: some View {
        Form {
            Section {
                if BiometricAutoUnlockPolicy.allowsAutomaticUnlock {
                    Toggle(isOn: $autoUnlockWithFaceID) {
                        if biometricType == .touchID {
                            Text("Auto-Unlock with Touch ID")
                        } else {
                            Text("Auto-Unlock with Face ID")
                        }
                    }
                }
                Toggle("Lock When App Goes to Background", isOn: $lockOnBackground)
                    .accessibilityIdentifier("settings.security.lock-on-background-toggle")

                Picker("Auto-Lock Timeout", selection: $autoLockTimeout) {
                    ForEach(SettingsService.AutoLockTimeout.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
            } footer: {
                if BiometricAutoUnlockPolicy.allowsAutomaticUnlock {
                    if biometricType == .touchID {
                        Text("Auto-Unlock with Touch ID prompts after a database is opened. When background locking is off, KeeForge still uses the auto-lock timeout and locks the next time the app becomes active after that deadline has passed.")
                    } else {
                        Text("Auto-Unlock with Face ID prompts after a database is opened. When background locking is off, KeeForge still uses the auto-lock timeout and locks the next time the app becomes active after that deadline has passed.")
                    }
                } else {
                    Text("When background locking is off, KeeForge still uses the auto-lock timeout and locks the next time the app becomes active after that deadline has passed.")
                }
            }

            Section {
                Picker("Require Master Password", selection: $quickUnlockPasswordInterval) {
                    ForEach(SettingsService.QuickUnlockPasswordInterval.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .accessibilityIdentifier("settings.security.require-password-picker")
            } footer: {
                Text("Face ID and Touch ID stop unlocking a database this long after its master password was last entered, until you enter it again. With Always, KeeForge saves no unlock key and asks for the master password every time. This also applies to AutoFill.")
            }

            Section {
                Picker("Authentication Grace Period", selection: $authenticationGracePeriod) {
                    ForEach(SettingsService.AuthenticationGracePeriod.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .accessibilityIdentifier("settings.security.authentication-grace-picker")
            } footer: {
                Text("Sets how long passwords and protected fields can be shown and copied without asking again after you unlock a database or authenticate. Never Ask has no time limit. Locking the database or leaving KeeForge ends it either way. AutoFill is not affected.")
            }
        }
        .navigationTitle("Security")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PrivacySettingsView: View {
    @Binding var clipboardTimeout: SettingsService.ClipboardTimeout
    @Binding var blockScreenCapture: Bool
    @Binding var hideKeyFileName: Bool
    @Binding var searchProtectedFields: Bool

    var body: some View {
        Form {
            Section {
                Toggle("Hide During Screen Recording and Sharing", isOn: $blockScreenCapture)
                    .accessibilityIdentifier("settings.block-screen-capture.toggle")
            } footer: {
                Text("Covers KeeForge while your screen is recorded, shared, mirrored, or shown with AirPlay. When off, anything KeeForge shows can be recorded or seen on the other screen. KeeForge stays covered in the app switcher either way.")
            }

            Section {
                Picker("Clipboard Clear Timeout", selection: $clipboardTimeout) {
                    ForEach(SettingsService.ClipboardTimeout.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
            }

            Section {
                Toggle("Hide Key File Name", isOn: $hideKeyFileName)
                    .accessibilityIdentifier("settings.security.hide-key-file-name-toggle")
            } footer: {
                Text("The unlock screen shows “Key file selected” instead of the file name. Database Details still shows the name.")
            }

            Section {
                Toggle("Search Protected Fields", isOn: $searchProtectedFields)
                    .accessibilityIdentifier("settings.security.search-protected-fields-toggle")
            } footer: {
                Text("Search also finds entries by a username, URL, or notes the database marks protected. Results keep them hidden. AutoFill always searches them.")
            }
        }
        .navigationTitle("Privacy")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AutoFillSettingsView: View {
    @Binding var quickAutoFillEnabled: Bool
    @Binding var autoFillCopyTOTP: Bool
    /// The app's shared list view model (or `DatabaseDetailsView`'s fallback bridge).
    /// All per-database toggles must go through its `setAutoFillEnabled` —
    /// never `DatabaseListStore` directly — so disabling does targeted
    /// identity removal and enabling republishes the open session immediately
    /// via the installed `autoFillEnabledRefreshHandler`.
    /// It also owns the system-provider state, so this screen and the database
    /// list's tip banner cannot disagree about whether AutoFill is authorized.
    let listViewModel: DatabaseListViewModel
    let clearEntries: () -> Void
    @State private var isClearEntriesConfirmationPresented = false
    @State private var selectionAlert: DocumentPickerService.SelectionAlert?

    private var isProviderEnabled: Bool? { listViewModel.isAutoFillProviderEnabled }

    var body: some View {
        Form {
            providerSection

            Section {
                Toggle("Quick AutoFill", isOn: $quickAutoFillEnabled)
            } footer: {
                Text("KeeForge suggests credentials from the databases selected below in the keyboard bar. Authentication is required when you tap a suggestion.")
            }

            databasesSection

            // The Mac extension supplies verification codes directly. This
            // copy fallback stays iOS-only because its pasteboard expiration
            // survives the short-lived extension process there.
            Section {
                Toggle("Copy Verification Code on AutoFill", isOn: $autoFillCopyTOTP)
                    .accessibilityIdentifier("settings.autofill.copy-totp")
            } footer: {
                Text("When AutoFill fills a password, it also copies the entry's verification code for code fields iOS does not recognize. You'll confirm the fill in KeeForge, and the code clears after the Clipboard Clear Timeout. With Never, it stays until you copy something else.")
            }

            clearEntriesSection
        }
        .navigationTitle("AutoFill")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            listViewModel.reload()
        }
        .task {
            await listViewModel.refreshAutoFillStatus()
        }
        .onAppDidBecomeActive {
            Task { await listViewModel.refreshAutoFillStatus() }
        }
        .alert(item: $selectionAlert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("OK")))
        }
    }

    private var databasesSection: some View {
        Section {
            if listViewModel.databases.isEmpty {
                Text("No databases added yet")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(listViewModel.databases) { reference in
                    Toggle(
                        reference.displayName,
                        isOn: Binding(
                            get: { currentReference(for: reference).autoFillEnabled },
                            set: { enabled in
                                Task {
                                    let outcome = await listViewModel.setAutoFillEnabled(enabled, for: currentReference(for: reference))
                                    if outcome != .saved && outcome != .unchanged {
                                        selectionAlert = .init(title: String(localized: "AutoFill"), message: CocoaError(.fileWriteUnknown).localizedDescription)
                                    }
                                }
                            }
                        )
                    )
                    .accessibilityIdentifier("settings.autofill.database-toggle.\(reference.id.uuidString)")
                }
            }
        } header: {
            Text("Databases")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if isProviderEnabled == false {
                    Text("These selections only take effect once KeeForge is enabled as an AutoFill provider above.")
                }

                if quickAutoFillEnabled,
                   listViewModel.databases.contains(where: { $0.autoFillEnabled }) == false {
                    Text("AutoFill is on, but no databases are selected.")
                }

            }
        }
    }

    private var clearEntriesSection: some View {
        Section {
            Button("Clear AutoFill Entries", role: .destructive) {
                isClearEntriesConfirmationPresented = true
            }
            .accessibilityIdentifier("settings.autofill.clear-entries")
            .confirmationDialog(
                "Clear AutoFill Entries?",
                isPresented: $isClearEntriesConfirmationPresented
            ) {
                // Deliberately no republish of the currently open database
                // after clearing: the user asked for an empty store now.
                // Suggestions rebuild as enabled databases are next unlocked.
                Button("Clear Entries", role: .destructive) {
                    clearEntries()
                }
                .accessibilityIdentifier("settings.autofill.clear-entries.confirm")

                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes all suggestions from AutoFill. Suggestions return the next time you unlock each database that has AutoFill turned on.")
            }
        }
    }

    private func currentReference(for reference: DatabaseReference) -> DatabaseReference {
        listViewModel.databases.first(where: { $0.id == reference.id }) ?? reference
    }

    private var providerSection: some View {
        Section {
            LabeledContent(providerStatusTitle, value: providerStatusText)
                .accessibilityIdentifier("settings.autofill.provider-status")
                .accessibilityValue(providerStatusText)

            // The manual route has to stay available while the provider is off:
            // the system can refuse the one-tap prompt outright, and it tears this
            // sheet down when the prompt closes, so a user it does not work for
            // otherwise has no way into Settings from inside KeeForge.
            if isProviderEnabled == false {
                Button("Turn On AutoFill") {
                    Task { await listViewModel.requestEnableAutoFill() }
                }
                .accessibilityIdentifier("settings.autofill.turn-on")
            }

            Button("Open iOS AutoFill Settings") {
                Task { await AutoFillStatusService.openAutoFillSettings() }
            }
            .accessibilityIdentifier("settings.autofill.open-ios-settings")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if isProviderEnabled == false {
                    Text("KeeForge isn't enabled as an AutoFill provider yet. Turn it on to fill passwords in Safari and other apps.")

                    if listViewModel.isAutoFillEnableRequestRejected {
                        Text("The last attempt did not turn it on. Open iOS AutoFill Settings and enable KeeForge there.")
                    }
                } else if isProviderEnabled == true {
                    Text("KeeForge is enabled as an AutoFill provider.")
                }
            }
        }
    }

    /// `LabeledContent(_:value:)` takes plain `String`s, so the title and the
    /// value both have to go through the catalog explicitly — a bare literal
    /// here ships as English.
    private var providerStatusTitle: String {
        String(localized: "AutoFill in iOS")
    }

    private var providerStatusText: String {
        guard let isProviderEnabled else { return "—" }
        return isProviderEnabled ? String(localized: "On") : String(localized: "Off")
    }
}

struct DisplaySettingsView: View {
    @Binding var showWebsiteIcons: Bool
    @Binding var showDatabaseUsageStats: Bool
    @Binding var showPasswordStrengthInLists: Bool
    @Binding var showWhatsNewAfterUpdates: Bool
    @Binding var appearanceMode: SettingsService.AppearanceMode
    @Binding var appAccentColor: SettingsService.AppAccentColor?
    @Binding var sortOrder: DatabaseViewModel.SortOrder
    @Binding var sortAscending: Bool
    let clearFaviconCache: () -> Void

    var body: some View {
        Form {
            themeSection
            sortSection
            privacySection
            displaySection
            whatsNewSection

            if showWebsiteIcons {
                Section {
                    Button("Clear Favicon Cache", role: .destructive) {
                        clearFaviconCache()
                    }
                    .accessibilityIdentifier("settings.display.clear-favicon-cache")
                }
            }
        }
        .navigationTitle("Display")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var themeSection: some View {
        Section {
            Picker("Theme", selection: $appearanceMode) {
                ForEach(SettingsService.AppearanceMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .accessibilityIdentifier("settings.display.theme-picker")

            ColorPicker(
                "Accent Color",
                selection: Binding(
                    get: { appAccentColor?.color ?? Color("AccentColor") },
                    set: { appAccentColor = SettingsService.AppAccentColor(color: $0) }
                ),
                supportsOpacity: false
            )
            .accessibilityIdentifier("settings.display.accent-color-picker")

            if appAccentColor != nil {
                Button("Use Default Accent Color") {
                    appAccentColor = nil
                }
                .accessibilityIdentifier("settings.display.accent-color-reset")
            }
        }
    }

    private var privacySection: some View {
        Section {
            Toggle("Show Usage Stats in Database List", isOn: $showDatabaseUsageStats)
                .accessibilityIdentifier("settings.display.usage-stats-toggle")
        } header: {
            Text("Privacy")
        }
    }

    private var whatsNewSection: some View {
        Section {
            Toggle("Show What's New After Updates", isOn: $showWhatsNewAfterUpdates)
                .accessibilityIdentifier("settings.display.whats-new-toggle")
        }
    }

    private var displaySection: some View {
        Section {
            Toggle("Download Website Favicons", isOn: $showWebsiteIcons)
                .accessibilityIdentifier("settings.display.favicons-toggle")
        } header: {
            Text("Display")
        } footer: {
            if showWebsiteIcons {
                Text("Fetches icons from DuckDuckGo. Only the website domain is sent.")
            }
        }
    }

    private var sortSection: some View {
        Section {
            Picker("Default Sort Order", selection: $sortOrder) {
                ForEach(DatabaseViewModel.SortOrder.allCases, id: \.self) { order in
                    Text(order.title).tag(order)
                }
            }

            Picker("Sort Direction", selection: $sortAscending) {
                Text("Ascending").tag(true)
                Text("Descending").tag(false)
            }
            .disabled(!sortOrder.usesDirection)

            Toggle("Show Password Strength", isOn: $showPasswordStrengthInLists)
                .accessibilityIdentifier("settings.display.password-strength-toggle")
        } header: {
            Text("Entry List")
        } footer: {
            Text("Rows show each password's rating without asking you to authenticate, so anyone who can see your screen can see it.")
        }
    }
}

private struct CloudAccountsSettingsView: View {
    let settings: AppSettingsViewModel
    @State private var pendingCloudAccountSignOut: CloudAccount?
    @State private var certificateAccount: CloudAccount?

    var body: some View {
        Form {
            Section {
                NavigationLink("Cloud Recovery") { CloudRecoveryView() }
                    .accessibilityIdentifier("databases.cloud-recovery")
            }
            Section {
                if settings.cloudAccounts.isEmpty {
                    Text("No cloud accounts connected")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(settings.cloudAccounts) { account in
                        HStack {
                            Label {
                                Text(account.displayName)
                            } icon: {
                                CloudProviderIcon(provider: account.providerKind)
                            }
                            .accessibilityIdentifier("settings.cloud.account.label")

                            Spacer()

                            Button("Sign Out", role: .destructive) {
                                pendingCloudAccountSignOut = account
                            }
                            .confirmationDialog(
                                "Disconnect Cloud Account?",
                                isPresented: Binding(
                                    get: { pendingCloudAccountSignOut?.id == account.id },
                                    set: { isPresented in
                                        if !isPresented {
                                            pendingCloudAccountSignOut = nil
                                        }
                                    }
                                )
                            ) {
                                Button("Disconnect", role: .destructive) {
                                    settings.signOut(account)
                                    pendingCloudAccountSignOut = nil
                                }

                                Button("Cancel", role: .cancel) {
                                    pendingCloudAccountSignOut = nil
                                }
                            } message: {
                                Text("Disconnect \(account.displayName)? KeeForge will keep any cached cloud databases until you remove them.")
                            }
                            .accessibilityIdentifier("settings.cloud.signout.button")
                        }

                        if WebDAVClientCertificateView.manager(for: account) != nil {
                            Button("Client Certificate…") { certificateAccount = account }
                                .accessibilityIdentifier("settings.cloud.certificate.button")
                        }
                    }
                }
            } header: {
                Text("Cloud Accounts")
            } footer: {
                if settings.cloudAccounts.isEmpty {
                    Text("Add a cloud database from the database list to connect an account.")
                } else {
                    Text("Signing out disconnects future syncs but keeps cached cloud databases available until you remove them.")
                }
            }
        }
        .sheet(item: $certificateAccount) { account in
            WebDAVClientCertificateView(account: account)
        }
    }
}

private struct AboutSettingsView: View {
    var body: some View {
        Form {
            AboutSectionContent()
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AboutSectionContent: View {
    var body: some View {
        aboutSection
    }

    private var aboutSection: some View {
        Section("About") {
            LabeledContent("App", value: "KeeForge")

            LabeledContent("Version", value: AppVersion.withCommit)

            Link(destination: URL(string: "mailto:support@keeforge.com")!) {
                AboutLinkLabel(title: "Contact Support", systemImage: "envelope")
            }

            Link(destination: URL(string: "https://github.com/KeeForge/KeeForge/issues")!) {
                AboutLinkLabel(title: "Report a Bug", systemImage: "ladybug")
            }

            Link(destination: URL(string: "https://github.com/KeeForge/KeeForge")!) {
                AboutLinkLabel(title: "Source Code", systemImage: "chevron.left.forwardslash.chevron.right")
            }

            NavigationLink {
                AcknowledgmentsView()
            } label: {
                Label("Acknowledgments", systemImage: "doc.text")
            }
        }
    }
}

/// A link row that reads like the navigation rows beside it: the icon keeps
/// the tint, the title takes the text color. `Color.primary`, not `.primary`,
/// because inside a link label the hierarchical styles follow the tint.
private struct AboutLinkLabel: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        Label {
            Text(title)
                .foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: systemImage)
        }
    }
}

private enum AppVersion {
    static var short: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
    }

    static var withCommit: String {
        let commit = Bundle.main.object(forInfoDictionaryKey: "GITCommitHash") as? String
        let trimmedCommit = commit?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayCommit = if let trimmedCommit, trimmedCommit.isEmpty == false {
            trimmedCommit
        } else {
            "dev"
        }
        return "\(short) (\(displayCommit))"
    }
}
#endif

extension SettingsService.AppAccentColor {
    var color: Color {
        Color(.sRGB, red: redComponent, green: greenComponent, blue: blueComponent, opacity: 1)
    }

    @MainActor
    init(color: Color) {
        let resolved = color.resolve(in: EnvironmentValues())
        self.init(
            red: Double(resolved.red),
            green: Double(resolved.green),
            blue: Double(resolved.blue)
        )
    }
}
