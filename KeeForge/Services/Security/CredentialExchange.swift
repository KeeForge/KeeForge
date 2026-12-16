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

    /// Shows the system's export flow, then hands over what `entries` returns.
    /// `entries` runs only after the user picked the destination app; when it
    /// throws, nothing is handed over.
    @MainActor
    static func export(
        from anchor: ASPresentationAnchor,
        entries: @MainActor () async throws -> [ExportedEntry]
    ) async throws {
        let manager = ASCredentialExportManager(presentationAnchor: anchor)
        let options = try await manager.requestExport()
        let exported = try await entries()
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
                    case .wifi(let network):
                        exchanged.wifiNetworks.append(ExchangedItem.WiFiNetwork(
                            ssid: network.ssid?.value ?? "",
                            securityType: network.networkSecurityType?.value ?? "",
                            passphrase: network.passphrase?.value ?? "",
                            isHidden: network.hidden?.value.lowercased() == "true"
                        ))
                        hasItemCredential = true
                    case .sshKey(let key):
                        exchanged.sshKeys.append(ExchangedItem.SSHKey(
                            privateKey: key.privateKey,
                            comment: key.keyComment ?? ""
                        ))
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

    /// One account holding one item per entry. Account and item IDs are
    /// random and every date is the export's, so an export says nothing about
    /// the database it came from.
    static func exportedData(
        _ entries: [ExportedEntry],
        formatVersion: ASExportedCredentialData.FormatVersion,
        timestamp: Date = .now
    ) -> ASExportedCredentialData {
        let items = entries.map { entry in
            let urls = entry.item.urls.compactMap { URL(string: $0, encodingInvalidCharacters: false) }
            return ASImportableItem(
                id: randomIdentifier(),
                created: timestamp,
                lastModified: timestamp,
                title: entry.item.title,
                scope: urls.isEmpty ? nil : ASImportableCredentialScope(urls: urls),
                credentials: credentials(of: entry),
                tags: entry.item.tags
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

    /// The Credential Exchange Format's network security types.
    private static let wifiSecurityTypes: Set<String> = [
        "unsecured", "wpa-personal", "wpa2-personal", "wpa3-personal", "wep",
    ]

    /// Field types follow the Credential Exchange Format; an empty value is
    /// left out. SSH keys are never exported: `ExchangedItem.sshKeys` stays
    /// unread here.
    private static func credentials(of entry: ExportedEntry) -> [ASImportableCredential] {
        func field(_ value: String, _ type: ASImportableEditableField.FieldType = .string,
                   label: String? = nil) -> ASImportableEditableField? {
            value.isEmpty ? nil : ASImportableEditableField(id: nil, fieldType: type, value: value, label: label)
        }
        func yearMonth(_ value: String) -> ASImportableEditableField? {
            field(value, value.wholeMatch(of: /[0-9]{4}-(0[1-9]|1[0-2])/) == nil ? .string : .yearMonth)
        }

        let item = entry.item
        var credentials: [ASImportableCredential] = item.logins.map { login in
            .basicAuthentication(.init(userName: field(login.userName), password: field(login.password, .concealedString)))
        }
        if let passkey = entry.passkey {
            credentials.append(.passkey(ASImportableCredential.Passkey(
                credentialID: passkey.credentialID,
                relyingPartyIdentifier: passkey.relyingPartyID,
                userName: passkey.userName,
                userDisplayName: passkey.userDisplayName,
                userHandle: passkey.userHandle,
                key: passkey.privateKey
            )))
        }
        for code in item.codes {
            guard let algorithm = algorithm(of: code) else { continue }
            credentials.append(.totp(.init(
                secret: code.secret,
                period: UInt16(clamping: code.period),
                digits: UInt16(clamping: code.digits),
                userName: code.userName.isEmpty ? nil : code.userName,
                algorithm: algorithm,
                issuer: code.issuer.isEmpty ? nil : code.issuer
            )))
        }
        for card in item.cards {
            credentials.append(.creditCard(.init(
                number: field(card.number, .concealedString),
                fullName: field(card.holderName),
                cardType: field(card.cardType),
                verificationNumber: field(card.verificationNumber, .concealedString),
                pin: field(card.pin, .concealedString),
                expiryDate: yearMonth(card.expiry),
                validFrom: yearMonth(card.validFrom)
            )))
        }
        for network in item.wifiNetworks {
            let securityType = wifiSecurityTypes.contains(network.securityType) ? .wifiNetworkSecurityType : ASImportableEditableField.FieldType.string
            credentials.append(.wifi(.init(
                ssid: field(network.ssid),
                networkSecurityType: field(network.securityType, securityType),
                passphrase: field(network.passphrase, .concealedString),
                hidden: network.isHidden ? field("true", .boolean) : nil
            )))
        }
        for note in item.notes {
            if let content = field(note) {
                credentials.append(.note(.init(content: content)))
            }
        }
        let fields = item.fields.compactMap { field($0.value, $0.isConcealed ? .concealedString : .string, label: $0.label) }
        if fields.isEmpty == false {
            credentials.append(.customFields(.init(fields: fields)))
        }
        return credentials
    }

    private static func algorithm(of code: ExchangedItem.VerificationCode) -> ASImportableCredential.TOTP.Algorithm? {
        switch code.algorithm {
        case .sha1: .sha1
        case .sha256: .sha256
        case .sha512: .sha512
        case nil: nil
        }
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
