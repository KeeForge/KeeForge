#if os(macOS)
import XCTest
@testable import KeeForge

@MainActor
final class MacConnectServerModelTests: XCTestCase {
    func testOnlyServerTypesAndSwitchPreservesEachFormAndWarningOptIn() {
        let model = MacConnectServerModel(prefill: false)
        XCTAssertEqual(MacConnectServerModel.serverTypes, [.webDAV, .ftp])
        model.webDAV.serverURL = "https://vault.test/"
        model.webDAV.password = "web secret"
        model.serverType = .ftp
        model.ftp.password = "ftp secret"
        XCTAssertFalse(model.showsFTPWarnings)
        model.ftp.allowsUnencryptedFTP = true
        XCTAssertTrue(model.showsFTPWarnings)
        model.serverType = .webDAV
        XCTAssertEqual(model.webDAV.serverURL, "https://vault.test/")
        XCTAssertEqual(model.webDAV.password, "web secret")
        model.clearSecrets()
        XCTAssertEqual(model.webDAV.password, "")
        XCTAssertEqual(model.ftp.password, "")
    }

    func testNextcloudChoiceIsTheWebDAVFormInNextcloudMode() {
        XCTAssertEqual(MacConnectServerModel.ServerChoice.allCases, [.nextcloud, .webDAV, .ftp])
        let model = MacConnectServerModel(prefill: false)
        XCTAssertEqual(model.serverChoice, .webDAV)
        model.serverChoice = .nextcloud
        XCTAssertEqual(model.serverType, .webDAV)
        XCTAssertTrue(model.webDAV.isNextcloud)
        model.serverChoice = .ftp
        XCTAssertEqual(model.serverType, .ftp)
        XCTAssertEqual(model.serverChoice, .ftp)
        model.serverChoice = .webDAV
        XCTAssertFalse(model.webDAV.isNextcloud)
        XCTAssertEqual(model.serverChoice, .webDAV)
    }

    func testDefaultFormsConnectThroughTheRegistryProviders() {
        XCTAssertTrue((MacConnectServerModel.webDAVConnector as AnyObject)
            === (CloudProviderRegistry.provider(for: CloudProviderKind.webDAV.rawValue) as AnyObject))
        XCTAssertTrue((MacConnectServerModel.ftpConnector as AnyObject)
            === (CloudProviderRegistry.provider(for: CloudProviderKind.ftp.rawValue) as AnyObject))
    }

    func testDismissedErrorKeepsTheFormAndTheSameErrorShowsAgain() async {
        for kind in MacConnectServerModel.serverTypes {
            let model = MacConnectServerModel(serverType: kind, prefill: false)
            model.webDAV.username = "alex"
            model.ftp.username = "alex"
            _ = await model.connect()
            let message = model.errorMessage
            XCTAssertNotNil(message)

            model.errorMessage = nil

            XCTAssertNil(model.webDAV.errorMessage)
            XCTAssertNil(model.ftp.errorMessage)
            XCTAssertEqual(kind == .ftp ? model.ftp.username : model.webDAV.username, "alex")
            _ = await model.connect()
            XCTAssertEqual(model.errorMessage, message)
        }
    }

    func testConnectionYieldsAccountAndEndDropsLateSuccessAndFailure() async {
        let recentKey = "KeeForge.macRecentServer.\(CloudProviderKind.webDAV.rawValue)"
        let savedRecent = SharedVaultStore.cloudAccountDefaults.object(forKey: recentKey)
        defer {
            if let savedRecent {
                SharedVaultStore.cloudAccountDefaults.set(savedRecent, forKey: recentKey)
            } else {
                SharedVaultStore.cloudAccountDefaults.removeObject(forKey: recentKey)
            }
        }
        for end in [false, true] {
            for fails in [false, true] {
                let connector = P8ConnectGate()
                let form = WebDAVConnectViewModel(connector: connector)
                form.serverURL = "https://vault.test/"
                form.username = "alex"
                form.password = "secret"
                let model = MacConnectServerModel(webDAV: form, prefill: false)
                let task = Task { await model.connect() }
                await connector.started()
                XCTAssertTrue(model.isConnecting)
                if end { model.clearSecrets() }
                await connector.finish(fails: fails)
                let account = await task.value
                XCTAssertEqual(account?.id, !end && !fails ? "account" : nil)
                XCTAssertFalse(model.isConnecting)
                if end || !fails { XCTAssertEqual(form.password, "") }
                if end { XCTAssertNil(form.errorMessage) }
                model.clearSecrets()
            }
        }
    }

    func testRecentlyConnectedAccountWinsOverAlphabeticalAndInsertionOrder() async throws {
        let provider = CloudProviderKind.webDAV.rawValue
        let recentKey = "KeeForge.macRecentServer.\(provider)"
        let savedRecent = SharedVaultStore.cloudAccountDefaults.object(forKey: recentKey)
        SharedVaultStore.cloudAccountDefaults.removeObject(forKey: recentKey)
        let first = CloudAccount(id: "p8-first-\(UUID())", displayName: "A", provider: provider)
        let later = CloudAccount(id: "p8-later-\(UUID())", displayName: "Z", provider: provider)
        var credentials: [String: Data] = [:]
        for account in [first, later] {
            CloudAccountStore.upsert(account)
            let credential = WebDAVCredential(serverURL: "https://" + account.displayName.lowercased() + ".test/", username: account.displayName, password: "stored")
            credentials[account.id] = try JSONEncoder().encode(credential)
        }
        defer {
            for account in [first, later] {
                CloudAccountStore.remove(provider: provider, accountId: account.id)
            }
            if let savedRecent {
                SharedVaultStore.cloudAccountDefaults.set(savedRecent, forKey: recentKey)
            } else {
                SharedVaultStore.cloudAccountDefaults.removeObject(forKey: recentKey)
            }
        }
        let storedCredentials = credentials
        let before = MacConnectServerModel(credentialData: { requestedProvider, id in
            requestedProvider == provider ? storedCredentials[id] : nil
        })
        XCTAssertEqual(before.webDAV.serverURL, "https://z.test/", "Without a recent connection, the later account wins")
        XCTAssertEqual(before.webDAV.username, "Z")
        before.clearSecrets()

        let connector = P8ConnectGate(accountID: first.id)
        let form = WebDAVConnectViewModel(connector: connector)
        form.serverURL = "https://a.test/"; form.username = "A"; form.password = "new"
        let model = MacConnectServerModel(webDAV: form, prefill: false)
        let connection = Task { await model.connect() }
        await connector.started()
        await connector.finish(fails: false)
        let connected = await connection.value
        XCTAssertEqual(connected?.id, first.id)
        let next = MacConnectServerModel(credentialData: { requestedProvider, id in
            requestedProvider == provider ? storedCredentials[id] : nil
        })
        XCTAssertEqual(next.webDAV.serverURL, "https://a.test/")
        XCTAssertEqual(next.webDAV.username, "A")
        XCTAssertEqual(next.webDAV.password, "")
        next.clearSecrets(); model.clearSecrets()
    }

    func testPrefillsLatestServerAndUsernameWithoutPassword() throws {
        let id = "p8-prefill-\(UUID())"
        let account = CloudAccount(id: id, displayName: "Test", provider: CloudProviderKind.webDAV.rawValue)
        let credential = WebDAVCredential(serverURL: "http://vault.test/", username: "alex", password: "stored secret")
        CloudAccountStore.upsert(account)
        let storedCredential = try JSONEncoder().encode(credential)
        defer {
            CloudAccountStore.remove(provider: account.provider, accountId: id)
        }
        let model = MacConnectServerModel(credentialData: { provider, accountID in
            provider == account.provider && accountID == id ? storedCredential : nil
        })
        XCTAssertEqual(model.webDAV.serverURL, "http://vault.test/")
        XCTAssertEqual(model.webDAV.username, "alex")
        XCTAssertTrue(model.webDAV.allowsUnencryptedHTTP)
        XCTAssertEqual(model.webDAV.password, "")
        model.clearSecrets()
    }
}

actor P8ConnectGate: WebDAVConnecting {
    private let accountID: String
    private var answer: CheckedContinuation<CloudAccount, Error>?
    private var start: CheckedContinuation<Void, Never>?

    init(accountID: String = "account") {
        self.accountID = accountID
    }

    func connect(_ configuration: WebDAVConnectionConfiguration) async throws -> CloudAccount {
        try await withCheckedThrowingContinuation {
            answer = $0
            start?.resume(); start = nil
        }
    }
    func started() async {
        if answer != nil { return }
        await withCheckedContinuation { start = $0 }
    }
    func finish(fails: Bool) {
        if fails { answer?.resume(throwing: CloudProviderError.notAuthenticated) }
        else { answer?.resume(returning: CloudAccount(id: accountID, displayName: "Test", provider: CloudProviderKind.webDAV.rawValue)) }
        answer = nil
    }
}
#endif
