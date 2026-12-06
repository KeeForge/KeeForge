import AuthenticationServices
import Foundation

/// The system's FIDO Credential Exchange: reading the passkeys another app
/// exports to KeeForge, and handing KeeForge's passkeys to the app the user
/// picks. The system moves the data between the two apps on this device.
@available(iOS 26.0, macOS 26.0, *)
enum CredentialExchange {
    static let exporterRelyingPartyIdentifier = "keeforge.com"
    static let exporterDisplayName = "KeeForge"

    /// The import token the system launches KeeForge with, once the user picked
    /// it as the destination of another app's export.
    static func importToken(from activity: NSUserActivity) -> UUID? {
        guard activity.activityType == ASCredentialExchangeActivity else { return nil }
        return activity.userInfo?[ASCredentialImportToken] as? UUID
    }

    @available(iOS 26.4, macOS 26.4, *)
    static func importBatch(token: UUID) async throws -> ExchangedPasskeyBatch {
        batch(from: try await ASCredentialImportManager().importCredentials(token: token))
    }

    /// Shows the system's export flow, then hands over what `passkeys` returns.
    /// `passkeys` runs only after the user picked the destination app; when it
    /// throws, nothing is handed over.
    @MainActor
    static func export(
        from anchor: ASPresentationAnchor,
        passkeys: @MainActor () async throws -> [ExchangedPasskey]
    ) async throws {
        let manager = ASCredentialExportManager(presentationAnchor: anchor)
        let options = try await manager.requestExport()
        let exported = try await passkeys()
        try await manager.exportCredentials(exportedData(exported, formatVersion: options.formatVersion))
    }

    /// Every passkey in every account and item; collections only group items
    /// that the accounts already list. Earlier systems do not report a
    /// passkey's extension state, so reading needs iOS or macOS 26.4.
    @available(iOS 26.4, macOS 26.4, *)
    static func batch(from data: ASExportedCredentialData) -> ExchangedPasskeyBatch {
        var passkeys: [ExchangedPasskey] = []
        var otherCredentialCount = 0
        for account in data.accounts {
            for item in account.items {
                for credential in item.credentials {
                    guard case .passkey(let passkey) = credential else {
                        otherCredentialCount += 1
                        continue
                    }
                    passkeys.append(ExchangedPasskey(
                        itemTitle: item.title,
                        relyingPartyID: passkey.relyingPartyIdentifier,
                        userName: passkey.userName,
                        userDisplayName: passkey.userDisplayName,
                        credentialID: passkey.credentialID,
                        userHandle: passkey.userHandle,
                        privateKey: passkey.key,
                        carriesExtensionState: carriesExtensionState(passkey)
                    ))
                }
            }
        }
        return ExchangedPasskeyBatch(
            sourceName: data.exporterDisplayName,
            passkeys: passkeys,
            otherCredentialCount: otherCredentialCount
        )
    }

    /// One account holding one item per passkey. Account and item IDs are
    /// random and every date is the export's, so an export says nothing about
    /// the database it came from.
    static func exportedData(
        _ passkeys: [ExchangedPasskey],
        formatVersion: ASExportedCredentialData.FormatVersion,
        timestamp: Date = .now
    ) -> ASExportedCredentialData {
        let items = passkeys.map { passkey in
            ASImportableItem(
                id: randomIdentifier(),
                created: timestamp,
                lastModified: timestamp,
                title: passkey.itemTitle,
                credentials: [.passkey(ASImportableCredential.Passkey(
                    credentialID: passkey.credentialID,
                    relyingPartyIdentifier: passkey.relyingPartyID,
                    userName: passkey.userName,
                    userDisplayName: passkey.userDisplayName,
                    userHandle: passkey.userHandle,
                    key: passkey.privateKey
                ))]
            )
        }
        let account = ASImportableAccount(
            id: randomIdentifier(),
            userName: "",
            email: "",
            collections: [],
            items: items
        )
        return ASExportedCredentialData(
            accounts: [account],
            formatVersion: formatVersion,
            exporterRelyingPartyIdentifier: exporterRelyingPartyIdentifier,
            exporterDisplayName: exporterDisplayName,
            timestamp: timestamp
        )
    }

    /// Compared with an empty value, so a kind of state a later system adds
    /// counts too.
    @available(iOS 26.4, macOS 26.4, *)
    private static func carriesExtensionState(_ passkey: ASImportableCredential.Passkey) -> Bool {
        guard let extensions = passkey.fido2Extensions else { return false }
        return extensions != ASImportableFIDO2Extensions()
    }

    private static func randomIdentifier() -> Data {
        withUnsafeBytes(of: UUID().uuid) { Data($0) }
    }
}
