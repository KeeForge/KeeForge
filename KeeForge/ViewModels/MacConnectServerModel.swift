#if os(macOS)
import Foundation
import Observation

@MainActor @Observable
final class MacConnectServerModel {
    static let serverTypes: [CloudProviderKind] = [.webDAV, .ftp]
    var serverType: CloudProviderKind
    let webDAV: WebDAVConnectViewModel
    let ftp: FTPConnectViewModel
    private var ended = false

    init(serverType: CloudProviderKind = .webDAV,
         webDAV: WebDAVConnectViewModel = WebDAVConnectViewModel(connector: MacConnectServerModel.webDAVConnector),
         ftp: FTPConnectViewModel = FTPConnectViewModel(connector: MacConnectServerModel.ftpConnector),
         prefill: Bool = true,
         credentialData: @Sendable (String, String) -> Data? = { CloudTokenStore.tokenData(provider: $0, accountId: $1) }) {
        self.serverType = Self.serverTypes.contains(serverType) ? serverType : .webDAV
        self.webDAV = webDAV
        self.ftp = ftp
        if prefill { prefillAccounts(credentialData: credentialData) }
    }

    /// The registry's providers, so a UI-test run connects through its mock server as iOS does.
    static var webDAVConnector: any WebDAVConnecting {
        CloudProviderRegistry.provider(for: CloudProviderKind.webDAV.rawValue) as? any WebDAVConnecting ?? WebDAVCloudProvider.shared
    }
    static var ftpConnector: any FTPConnecting {
        CloudProviderRegistry.provider(for: CloudProviderKind.ftp.rawValue) as? any FTPConnecting ?? FTPCloudProvider.shared
    }

    convenience init(form: MacServerCredentialForm) {
        switch form {
        case .webDAV(let form): self.init(webDAV: form, prefill: false)
        case .ftp(let form): self.init(serverType: .ftp, ftp: form, prefill: false)
        }
    }

    /// The type picker's segments. Nextcloud is the WebDAV form set up for a Nextcloud server.
    enum ServerChoice: Hashable, CaseIterable, Identifiable {
        case nextcloud, webDAV, ftp
        var id: Self { self }
        var displayName: String {
            switch self {
            case .webDAV: CloudProviderKind.webDAV.displayName
            case .nextcloud: "Nextcloud"
            case .ftp: CloudProviderKind.ftp.displayName
            }
        }
    }

    var serverChoice: ServerChoice {
        get { serverType == .ftp ? .ftp : (webDAV.isNextcloud ? .nextcloud : .webDAV) }
        set {
            serverType = newValue == .ftp ? .ftp : .webDAV
            if newValue != .ftp { webDAV.isNextcloud = newValue == .nextcloud }
        }
    }

    var isConnecting: Bool { webDAV.isConnecting || ftp.isConnecting }
    var showsFTPWarnings: Bool { ftp.allowsUnencryptedFTP }
    var errorMessage: String? {
        get { serverType == .webDAV ? webDAV.errorMessage : ftp.errorMessage }
        set { if serverType == .webDAV { webDAV.errorMessage = newValue } else { ftp.errorMessage = newValue } }
    }

    func connect() async -> CloudAccount? {
        guard !ended, !isConnecting else { return nil }
        let account = serverType == .webDAV ? await webDAV.connect() : await ftp.connect()
        guard !ended, !Task.isCancelled else { clearSecrets(); return nil }
        if let account {
            SharedVaultStore.cloudAccountDefaults.set(account.id, forKey: Self.recentAccountKey(account.provider))
        }
        return account
    }

    func clearSecrets() {
        ended = true
        webDAV.cancelPendingConnection()
        ftp.cancelPendingConnection()
    }

    private static func recentAccountKey(_ provider: String) -> String { "KeeForge.macRecentServer." + provider }

    private func recentAccount(_ kind: CloudProviderKind) -> CloudAccount? {
        let accounts = CloudAccountStore.accounts.filter { $0.provider == kind.rawValue }
        let recent = SharedVaultStore.cloudAccountDefaults.string(forKey: Self.recentAccountKey(kind.rawValue))
        return accounts.first { $0.id == recent } ?? accounts.last
    }

    private func prefillAccounts(credentialData: (String, String) -> Data?) {
        if let account = recentAccount(.webDAV),
           let data = credentialData(account.provider, account.id),
           let credential = try? JSONDecoder().decode(WebDAVCredential.self, from: data) {
            webDAV.serverURL = credential.serverURL
            webDAV.username = credential.username
            webDAV.allowsUnencryptedHTTP = credential.serverURL.lowercased().hasPrefix("http://")
        }
        if let account = recentAccount(.ftp),
           let data = credentialData(account.provider, account.id),
           let credential = try? JSONDecoder().decode(FTPCredential.self, from: data) {
            ftp.serverURL = credential.serverURL
            ftp.username = credential.username
            ftp.allowsUnencryptedFTP = credential.serverURL.lowercased().hasPrefix("ftp://")
        }
    }
}
#endif
