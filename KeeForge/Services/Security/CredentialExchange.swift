import AuthenticationServices
import Foundation
import OneTimeCodes

/// The system's FIDO Credential Exchange: reading the passkeys and other items
/// another app exports to KeeForge, and handing KeeForge's passkeys to the app
/// the user picks. The system moves the data between the two apps on this device.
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
    static func importBatch(token: UUID) async throws -> ExchangedCredentialBatch {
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

    /// Every item in every account; collections only group items that the
    /// accounts already list. An item's passkeys are read on their own, its
    /// other supported credentials into one `ExchangedItem`. Earlier systems
    /// do not report a passkey's extension state, so reading needs iOS or
    /// macOS 26.4.
    @available(iOS 26.4, macOS 26.4, *)
    static func batch(from data: ASExportedCredentialData) -> ExchangedCredentialBatch {
        var passkeys: [ExchangedPasskey] = []
        var items: [ExchangedItem] = []
        var otherCredentialCount = 0
        for account in data.accounts {
            for item in account.items {
                var exchanged = ExchangedItem(
                    title: item.title,
                    urls: item.scope?.urls.map(\.absoluteString) ?? [],
                    tags: item.tags
                )
                var hasItemCredential = false
                for credential in item.credentials {
                    switch credential {
                    case .passkey(let passkey):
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
                    case .basicAuthentication(let login):
                        exchanged.logins.append(ExchangedItem.Login(
                            userName: login.userName?.value ?? "",
                            password: login.password?.value ?? ""
                        ))
                        hasItemCredential = true
                    case .totp(let code):
                        exchanged.codes.append(ExchangedItem.VerificationCode(
                            secret: code.secret,
                            period: Int(code.period),
                            digits: Int(code.digits),
                            algorithm: algorithm(of: code),
                            userName: code.userName ?? "",
                            issuer: code.issuer ?? ""
                        ))
                        hasItemCredential = true
                    case .note(let note):
                        exchanged.notes.append(note.content.value)
                        hasItemCredential = true
                    case .creditCard(let card):
                        exchanged.cards.append(ExchangedItem.Card(
                            number: card.number?.value ?? "",
                            holderName: card.fullName?.value ?? "",
                            expiry: card.expiryDate?.value ?? "",
                            verificationNumber: card.verificationNumber?.value ?? "",
                            pin: card.pin?.value ?? "",
                            cardType: card.cardType?.value ?? "",
                            validFrom: card.validFrom?.value ?? ""
                        ))
                        hasItemCredential = true
                    case .customFields(let custom):
                        exchanged.fields += custom.fields.map { field in
                            ExchangedItem.Field(
                                label: field.label ?? "",
                                value: field.value,
                                isConcealed: field.fieldType == .concealedString
                            )
                        }
                        hasItemCredential = true
                    default:
                        otherCredentialCount += 1
                    }
                }
                if hasItemCredential {
                    items.append(exchanged)
                }
            }
        }
        return ExchangedCredentialBatch(
            sourceName: data.exporterDisplayName,
            passkeys: passkeys,
            items: items,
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

    @available(iOS 26.4, macOS 26.4, *)
    private static func algorithm(of code: ASImportableCredential.TOTP) -> TOTPAlgorithm? {
        switch code.algorithm {
        case .sha1: .sha1
        case .sha256: .sha256
        case .sha512: .sha512
        @unknown default: nil
        }
    }

    private static func randomIdentifier() -> Data {
        withUnsafeBytes(of: UUID().uuid) { Data($0) }
    }
}
