#if os(iOS)
import AuthenticationServices
import SwiftUI
import UIKit

struct CloudFileBrowserView: View {
    let providerID: String
    /// Opens straight to the WebDAV form set up for a Nextcloud server.
    var isNextcloud = false
    let onSelect: (CloudDatabaseSelection) -> Void
    let onFailure: (Error) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var session: CloudFileBrowserSession
    @State private var isManualConnectPresented = false
    @State private var showsAllFiles = false
    @State private var driveSelectionTask: Task<Void, Never>?
    @State private var hasOfferedNextcloudForm = false

    init(
        providerID: String,
        isNextcloud: Bool = false,
        onSelect: @escaping (CloudDatabaseSelection) -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        self.providerID = providerID
        self.isNextcloud = isNextcloud
        self.onSelect = onSelect
        self.onFailure = onFailure
        _session = State(initialValue: CloudFileBrowserSession(providerID: providerID))
    }

    private var provider: CloudProvider? {
        session.provider
    }

    private func displayName(of provider: CloudProvider) -> String {
        isNextcloud ? "Nextcloud" : provider.displayName
    }

    var body: some View {
        NavigationStack {
            Group {
                if let drive = provider as? GoogleDriveCloudProvider {
                    ContentUnavailableView {
                        Label(drive.displayName, systemImage: drive.iconName)
                    } actions: {
                        Button("Choose Database…") { beginDriveSelection(drive) }
                            .buttonStyle(.borderedProminent)
                            .disabled(driveSelectionTask != nil)
                            .accessibilityIdentifier("cloud.browser.connect.button")
                    }
                } else if let provider {
                    if let selectedAccount = session.selectedAccount {
                        CloudFolderBrowserView(
                            provider: provider,
                            account: selectedAccount,
                            initialPath: nil,
                            showsAllFiles: $showsAllFiles,
                            onSelect: { file in
                                handleFileSelection(file, accountID: selectedAccount.id)
                            }
                        )
                    } else {
                        ContentUnavailableView {
                            Label {
                                Text("Connect \(displayName(of: provider))")
                            } icon: {
                                CloudProviderIcon(
                                    provider: CloudProviderKind(rawValue: provider.id),
                                    fallbackSystemName: provider.iconName,
                                    isNextcloud: isNextcloud
                                )
                            }
                        } description: {
                            VStack(spacing: 8) {
                                Text("Sign in to browse your \(displayName(of: provider)) databases.")
                                DropboxLowUserWarningNote(provider: provider)
                            }
                        } actions: {
                            Button("Connect") {
                                beginAuthentication()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(session.isAuthenticating)
                            .accessibilityIdentifier("cloud.browser.connect.button")
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "Cloud Provider Unavailable",
                        systemImage: "icloud.slash",
                        description: Text("This cloud provider is not available in the current build.")
                    )
                }
            }
            .navigationTitle(provider.map { displayName(of: $0) } ?? "Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        session.cancelPendingAuthentication()
                        dismiss()
                    }
                    .accessibilityIdentifier("cloud.browser.cancel.button")
                }

                if provider != nil, !(provider is GoogleDriveCloudProvider) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            if !session.accounts.isEmpty {
                                ForEach(session.accounts) { account in
                                    Button(account.displayName) {
                                        session.selectedAccountID = account.id
                                    }
                                }

                                Divider()
                            }

                            Button("Connect Another Account") {
                                beginAuthentication()
                            }
                        } label: {
                            Image(systemName: "person.crop.circle.badge.plus")
                        }
                        .disabled(session.isAuthenticating)
                        .accessibilityIdentifier("cloud.browser.account.menu")
                    }
                }
            }
        }
        .onDisappear { driveSelectionTask?.cancel() }
        .id(session.selectedAccountID)
        .task {
            if !(provider is GoogleDriveCloudProvider) { session.refreshAccounts() }
            if isNextcloud, !hasOfferedNextcloudForm {
                hasOfferedNextcloudForm = true
                isManualConnectPresented = true
            }
        }
        .sheet(isPresented: $isManualConnectPresented) {
            ManualConnectSheet(
                provider: session.provider,
                isNextcloud: isNextcloud,
                onConnected: { account in
                    session.adoptManualAccount(account)
                    isManualConnectPresented = false
                },
                onCancel: {
                    isManualConnectPresented = false
                }
            )
        }
    }

    private func beginDriveSelection(_ drive: GoogleDriveCloudProvider) {
        guard driveSelectionTask == nil else { return }
        driveSelectionTask = Task {
            defer { driveSelectionTask = nil }
            do {
                let selection = try await drive.selectDatabase(from: presentationAnchor())
                try Task.checkCancellation()
                onSelect(selection)
                dismiss()
            } catch is CancellationError {
            } catch CloudProviderError.authenticationCancelled {
            } catch {
                onFailure(error)
                dismiss()
            }
        }
    }

    private func beginAuthentication() {
        if session.usesManualConnectionForm {
            isManualConnectPresented = true
            return
        }

        Task {
            switch await session.authenticate(presentationAnchor: presentationAnchor) {
            case .authenticated:
                break
            case .cancelled:
                break
            case .failed(let error):
                onFailure(error)
                dismiss()
            }
        }
    }

    @MainActor
    private func handleFileSelection(_ file: CloudFile, accountID: String) {
        guard let selectedAccount = session.selectionAccount(matching: accountID) else { return }
        onSelect(
            CloudDatabaseSelection(
                provider: providerID,
                account: selectedAccount,
                file: file
            )
        )
        dismiss()
    }

    @MainActor
    private func presentationAnchor() -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return window
        }
        return ASPresentationAnchor()
    }
}

struct CloudFolderSelection: Hashable, Sendable {
    let provider: String
    let account: CloudAccount
    let folderPath: String?
    let displayPath: String
}

struct CloudFolderPickerView: View {
    let providerID: String
    let onSelect: (CloudFolderSelection) -> Void
    let onFailure: (Error) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var session: CloudFileBrowserSession
    @State private var isManualConnectPresented = false

    init(
        providerID: String,
        onSelect: @escaping (CloudFolderSelection) -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        self.providerID = providerID
        self.onSelect = onSelect
        self.onFailure = onFailure
        _session = State(initialValue: CloudFileBrowserSession(providerID: providerID))
    }

    private var provider: CloudProvider? {
        session.provider
    }

    var body: some View {
        NavigationStack {
            Group {
                if let provider {
                    if let selectedAccount = session.selectedAccount {
                        CloudDestinationFolderBrowserView(
                            provider: provider,
                            account: selectedAccount,
                            initialPath: nil,
                            displayPath: provider.displayName,
                            onSelect: { folderPath, displayPath in
                                handleFolderSelection(
                                    folderPath: folderPath,
                                    displayPath: displayPath,
                                    accountID: selectedAccount.id
                                )
                            }
                        )
                    } else {
                        ContentUnavailableView {
                            Label {
                                Text("Connect \(provider.displayName)")
                            } icon: {
                                CloudProviderIcon(
                                    provider: CloudProviderKind(rawValue: provider.id),
                                    fallbackSystemName: provider.iconName
                                )
                            }
                        } description: {
                            VStack(spacing: 8) {
                                Text("Sign in to browse your \(provider.displayName) folders.")
                                DropboxLowUserWarningNote(provider: provider)
                            }
                        } actions: {
                            Button("Connect") {
                                beginAuthentication()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(session.isAuthenticating)
                            .accessibilityIdentifier("cloud.folder.connect.button")
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "Cloud Provider Unavailable",
                        systemImage: "icloud.slash",
                        description: Text("This cloud provider is not available in the current build.")
                    )
                }
            }
            .navigationTitle(provider?.displayName ?? "Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        session.cancelPendingAuthentication()
                        dismiss()
                    }
                    .accessibilityIdentifier("cloud.folder.cancel.button")
                }

                if provider != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            if !session.accounts.isEmpty {
                                ForEach(session.accounts) { account in
                                    Button(account.displayName) {
                                        session.selectedAccountID = account.id
                                    }
                                }

                                Divider()
                            }

                            Button("Connect Another Account") {
                                beginAuthentication()
                            }
                        } label: {
                            Image(systemName: "person.crop.circle.badge.plus")
                        }
                        .disabled(session.isAuthenticating)
                        .accessibilityIdentifier("cloud.folder.account.menu")
                    }
                }
            }
        }
        .id(session.selectedAccountID)
        .macSheetFrame(minWidth: 520, minHeight: 460)
        .task {
            session.refreshAccounts()
        }
        .sheet(isPresented: $isManualConnectPresented) {
            ManualConnectSheet(
                provider: session.provider,
                onConnected: { account in
                    session.adoptManualAccount(account)
                    isManualConnectPresented = false
                },
                onCancel: {
                    isManualConnectPresented = false
                }
            )
        }
    }

    private func beginAuthentication() {
        if session.usesManualConnectionForm {
            isManualConnectPresented = true
            return
        }

        Task {
            switch await session.authenticate(presentationAnchor: presentationAnchor) {
            case .authenticated:
                break
            case .cancelled:
                break
            case .failed(let error):
                onFailure(error)
                dismiss()
            }
        }
    }

    @MainActor
    private func handleFolderSelection(folderPath: String?, displayPath: String, accountID: String) {
        guard let selectedAccount = session.selectionAccount(matching: accountID) else { return }
        onSelect(
            CloudFolderSelection(
                provider: providerID,
                account: selectedAccount,
                folderPath: folderPath,
                displayPath: displayPath
            )
        )
        dismiss()
    }

    @MainActor
    private func presentationAnchor() -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return window
        }
        return ASPresentationAnchor()
    }
}

/// The server/username/password form for providers that connect without a
/// hosted sign-in.
private struct ManualConnectSheet: View {
    let provider: CloudProvider?
    var isNextcloud = false
    let onConnected: (CloudAccount) -> Void
    let onCancel: () -> Void

    var body: some View {
        if let connector = provider as? WebDAVConnecting {
            WebDAVConnectView(connector: connector, isNextcloud: isNextcloud, onConnected: onConnected, onCancel: onCancel)
        } else if let connector = provider as? FTPConnecting {
            FTPConnectView(connector: connector, onConnected: onConnected, onCancel: onCancel)
        }
    }
}

private struct DropboxLowUserWarningNote: View {
    let provider: CloudProvider

    var body: some View {
        if provider.id == CloudProviderKind.dropbox.rawValue {
            Text("Note: Dropbox may warn that KeeForge has low number of users. That is normal for an indie app. KeeForge is open source and will only use the database file you choose to open or create.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

/// Renders a cloud provider glyph as a symbol image so it inherits font,
/// weight, tint, and dark/light appearance from its context exactly like a
/// built-in SF Symbol. Dropbox, OneDrive, and Nextcloud are custom template
/// symbols in the asset catalog; WebDAV and FTP use system symbols.
struct CloudProviderIcon: View {
    let provider: CloudProviderKind?
    var fallbackSystemName = "icloud"
    /// Nextcloud is the WebDAV provider set up for a Nextcloud server, so it is not a provider kind.
    var isNextcloud = false

    var body: some View {
        switch provider {
        case .webDAV where isNextcloud:
            Image("NextcloudGlyph")
        case .dropbox:
            Image("DropboxGlyph")
        case .oneDrive:
            Image("OneDriveGlyph")
        case .googleDrive:
            Image(systemName: CloudProviderKind.googleDrive.iconName)
        case .webDAV:
            Image(systemName: CloudProviderKind.webDAV.iconName)
        case .ftp:
            Image(systemName: CloudProviderKind.ftp.iconName)
        case .none:
            Image(systemName: fallbackSystemName)
        }
    }
}

private struct CloudFolderBrowserView: View {
    let provider: CloudProvider
    let account: CloudAccount
    let initialPath: String?
    @Binding var showsAllFiles: Bool
    let onSelect: (CloudFile) -> Void

    @State private var viewModel: CloudFolderBrowserViewModel

    init(
        provider: CloudProvider,
        account: CloudAccount,
        initialPath: String?,
        showsAllFiles: Binding<Bool>,
        onSelect: @escaping (CloudFile) -> Void
    ) {
        self.provider = provider
        self.account = account
        self.initialPath = initialPath
        _showsAllFiles = showsAllFiles
        self.onSelect = onSelect
        _viewModel = State(initialValue: CloudFolderBrowserViewModel(path: initialPath))
    }

    var body: some View {
        Group {
            if viewModel.isLoading && viewModel.files.isEmpty {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage = viewModel.errorMessage, viewModel.files.isEmpty {
                ContentUnavailableView(
                    "Couldn’t Load Files",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else if viewModel.files.isEmpty {
                ContentUnavailableView {
                    Label("No Databases", systemImage: "doc")
                } description: {
                    Text("No KeePass databases were found in this location.")
                } actions: {
                    if !showsAllFiles {
                        Button("Show All Files") {
                            showsAllFiles = true
                        }
                        .accessibilityIdentifier("cloud.browser.show-all-files.button")
                    }
                }
            } else {
                List {
                    Section {
                        Toggle("Show All Files", isOn: $showsAllFiles)
                            .accessibilityIdentifier("cloud.browser.show-all-files.toggle")
                    }

                    Section {
                        ForEach(viewModel.files) { file in
                            fileRow(file)
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $viewModel.searchText, placement: .navigationBarDrawer(displayMode: .automatic))
        .task(id: viewModel.requestKey(accountID: account.id, includesAllFiles: showsAllFiles)) {
            await viewModel.load(provider: provider, accountID: account.id, includesAllFiles: showsAllFiles)
        }
    }

    @ViewBuilder
    private func fileRow(_ file: CloudFile) -> some View {
        if file.isFolder {
            NavigationLink {
                CloudFolderBrowserView(
                    provider: provider,
                    account: account,
                    initialPath: file.id,
                    showsAllFiles: $showsAllFiles,
                    onSelect: onSelect
                )
            } label: {
                Label(file.name, systemImage: "folder")
            }
            .accessibilityIdentifier("cloud.browser.file.row")
        } else {
            Button {
                onSelect(file)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(file.name, systemImage: "doc.text")
                    Text(file.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("cloud.browser.file.row")
        }
    }

    private var navigationTitle: String {
        if let initialPath,
           let lastComponent = initialPath.split(separator: "/").last,
           !lastComponent.isEmpty {
            return String(lastComponent)
        }

        return account.displayName
    }
}

private struct CloudDestinationFolderBrowserView: View {
    let provider: CloudProvider
    let account: CloudAccount
    let initialPath: String?
    let displayPath: String
    let onSelect: (_ folderPath: String?, _ displayPath: String) -> Void

    @State private var viewModel: CloudFolderBrowserViewModel

    init(
        provider: CloudProvider,
        account: CloudAccount,
        initialPath: String?,
        displayPath: String,
        onSelect: @escaping (_ folderPath: String?, _ displayPath: String) -> Void
    ) {
        self.provider = provider
        self.account = account
        self.initialPath = initialPath
        self.displayPath = displayPath
        self.onSelect = onSelect
        _viewModel = State(initialValue: CloudFolderBrowserViewModel(path: initialPath))
    }

    var body: some View {
        Group {
            if viewModel.isLoading && viewModel.files.isEmpty {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage = viewModel.errorMessage, viewModel.files.isEmpty {
                ContentUnavailableView(
                    "Couldn’t Load Folders",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else if folderFiles.isEmpty {
                ContentUnavailableView(
                    "No Folders",
                    systemImage: "folder",
                    description: Text("This location has no subfolders.")
                )
            } else {
                List(folderFiles) { folder in
                    NavigationLink {
                        CloudDestinationFolderBrowserView(
                            provider: provider,
                            account: account,
                            initialPath: folder.id,
                            displayPath: folder.path,
                            onSelect: onSelect
                        )
                    } label: {
                        Label(folder.name, systemImage: "folder")
                    }
                    .accessibilityIdentifier("cloud.folder.row")
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Create Here") {
                    onSelect(initialPath, displayPath)
                }
                .accessibilityIdentifier("cloud.folder.create-here")
            }
        }
        .task(id: viewModel.requestKey(accountID: account.id, includesAllFiles: false)) {
            await viewModel.load(provider: provider, accountID: account.id, includesAllFiles: false)
        }
    }

    private var folderFiles: [CloudFile] {
        viewModel.files.filter(\.isFolder)
    }

    private var navigationTitle: String {
        if let initialPath,
           let lastComponent = initialPath.split(separator: "/").last,
           !lastComponent.isEmpty {
            return String(lastComponent)
        }

        return account.displayName
    }
}
#endif
