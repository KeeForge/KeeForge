import CryptoKit
import Foundation
import OneTimeCodes

/// One entry as the credential exchange carries it: its passkey, and its
/// other fields as one item, the shape `ItemImport` reads back. Holds
/// plaintext secrets: keep a value only while the export is being handed over.
struct ExportedEntry: Sendable, Equatable {
    var item: ExchangedItem
    var passkey: ExchangedPasskey?
}

/// Reads entries into what the credential exchange hands to another app,
/// mapped so `ItemImport` and `PasskeyImport` read them back as the same
/// fields. Decrypts secrets: run off the main actor.
enum CredentialExport {
    enum Scope: Sendable {
        /// Only each entry's passkey, for systems whose import reads nothing else.
        case passkeys
        /// Passwords, websites, codes, notes, cards, Wi-Fi networks, custom
        /// fields and passkeys. Never attachments, so never an SSH key.
        case everything
    }

    struct Payload: Sendable {
        let entries: [ExportedEntry]
        /// Entries with a `{REF:…}`, which only resolves inside this database.
        let fieldReferenceCount: Int
        /// Entries whose password, code or passkey could not be read.
        let unreadableCount: Int
        /// Entries with nothing another app can receive, such as a title alone.
        let emptyCount: Int
    }

    private enum Skip: Error {
        case fieldReference
        case unreadable
        case empty
    }

    private static let cardFieldKeys = (
        number: "CardNumber", holderName: "CardHolderName", expiry: "Expiry",
        verificationNumber: "CVV", pin: "PIN", cardType: "CardType", validFrom: "ValidFrom"
    )
    /// Fields only a card has; `Expiry` and `PIN` alone also belong to other templates.
    private static let cardOnlyKeys = ["CardNumber", "CardHolderName", "CVV", "CardType", "ValidFrom"]

    static func payload(from entries: [KPEntry], scope: Scope, sessionKey: SymmetricKey) -> Payload {
        var exported: [ExportedEntry] = []
        var fieldReferenceCount = 0
        var unreadableCount = 0
        var emptyCount = 0
        for entry in entries {
            do {
                exported.append(try exportedEntry(entry, scope: scope, sessionKey: sessionKey))
            } catch Skip.fieldReference {
                fieldReferenceCount += 1
            } catch Skip.unreadable {
                unreadableCount += 1
            } catch {
                emptyCount += 1
            }
        }
        return Payload(entries: exported, fieldReferenceCount: fieldReferenceCount,
                       unreadableCount: unreadableCount, emptyCount: emptyCount)
    }

    private static func exportedEntry(_ entry: KPEntry, scope: Scope, sessionKey: SymmetricKey) throws -> ExportedEntry {
        var passkey: ExchangedPasskey?
        if entry.passkeyCredential != nil {
            guard let readable = PasskeyExport.passkey(from: entry, sessionKey: sessionKey) else { throw Skip.unreadable }
            passkey = readable
        }

        guard scope == .everything else {
            guard let passkey else { throw Skip.empty }
            let result = ExportedEntry(item: ExchangedItem(title: passkey.itemTitle), passkey: passkey)
            try refuseReferences(in: result)
            return result
        }

        guard let password = try? entry.password.decrypt(using: sessionKey) else { throw Skip.unreadable }
        var item = ExchangedItem(title: passkey?.itemTitle ?? entry.title, tags: entry.tags)
        var consumedKeys = PasskeyCredential.allFieldKeys

        // A website `URL` cannot carry goes to a custom field instead, so the value survives.
        // A protected URL is never a website to match, so it travels concealed like a protected `KP2A_URL_*`.
        var websiteFields: [ExchangedItem.Field] = []
        let websites = [(key: "URL", value: entry.url)] + entry.additionalURLFields
        for website in websites where website.value.isEmpty == false {
            consumedKeys.insert(website.key)
            if website.key == ProtectedStandardField.url.key, entry.isProtected(.url) {
                websiteFields.append(.init(label: website.key, value: website.value, isConcealed: true))
            } else if URL(string: website.value, encodingInvalidCharacters: false) != nil {
                item.urls.append(website.value)
            } else {
                websiteFields.append(.init(label: website.key, value: website.value, isConcealed: false))
            }
        }

        let fields = entry.customFields

        // An entry with a network name is a Wi-Fi network, its password the passphrase.
        let wifiKeys = ItemImport.wifiFieldKeys
        let networkName = fields[wifiKeys.ssid] ?? ""
        var loginPassword = password
        if networkName.isEmpty == false {
            item.wifiNetworks = [.init(
                ssid: networkName,
                securityType: fields[wifiKeys.securityType] ?? "",
                passphrase: password,
                isHidden: fields[wifiKeys.hidden]?.lowercased() == ItemImport.wifiHiddenValue
            )]
            consumedKeys.formUnion([wifiKeys.ssid, wifiKeys.securityType, wifiKeys.hidden])
            loginPassword = ""
        }

        // A passkey entry's website, and a user name equal to its passkey's, travel with the passkey.
        let hasLogin = if let passkey {
            loginPassword.isEmpty == false || (entry.username.isEmpty == false && entry.username != passkey.userName)
        } else {
            [entry.username, loginPassword].contains { $0.isEmpty == false } || item.urls.isEmpty == false
        }
        if hasLogin {
            item.logins = [.init(userName: entry.username, password: loginPassword)]
        }

        // An `otp` value the exchange format cannot describe, such as a Steam
        // or HOTP link, travels as a custom field so it is not lost.
        let otpURL = entry.otpURL ?? ""
        let isOTPAuthLink = otpURL.hasPrefix("otpauth://")
        let link = isOTPAuthLink ? try? OTPAuthURI(string: otpURL) : nil
        let otpIsCode = isOTPAuthLink ? link != nil : entry.totpConfig?.keeOTPSource?.fieldName == "otp"
        var otpField: ExchangedItem.Field?
        if otpURL.isEmpty == false, otpIsCode == false {
            otpField = .init(label: "otp", value: otpURL, isConcealed: entry.protectedStringKeys.contains("otp"))
        }
        if let config = entry.totpConfig, isOTPAuthLink == false || otpIsCode {
            guard let parameters = TOTPGenerator.parameters(for: config, sessionKey: sessionKey) else { throw Skip.unreadable }
            item.codes = [.init(
                secret: parameters.secret.withUnsafeBytes { Data($0) },
                period: parameters.period,
                digits: parameters.digits,
                algorithm: parameters.algorithm,
                userName: link?.accountName ?? "",
                issuer: link?.issuer ?? ""
            )]
        }

        if entry.notes.isEmpty == false {
            item.notes = [entry.notes]
        }

        if cardOnlyKeys.contains(where: { fields[$0]?.isEmpty == false }) {
            let keys = cardFieldKeys
            item.cards = [.init(
                number: fields[keys.number] ?? "",
                holderName: fields[keys.holderName] ?? "",
                expiry: fields[keys.expiry] ?? "",
                verificationNumber: fields[keys.verificationNumber] ?? "",
                pin: fields[keys.pin] ?? "",
                cardType: fields[keys.cardType] ?? "",
                validFrom: fields[keys.validFrom] ?? ""
            )]
            consumedKeys.formUnion([keys.number, keys.holderName, keys.expiry, keys.verificationNumber,
                                    keys.pin, keys.cardType, keys.validFrom])
        }

        item.fields = websiteFields
        for key in entry.orderedCustomFieldKeys(in: Set(fields.keys)) where consumedKeys.contains(key) == false {
            guard let value = fields[key], value.isEmpty == false else { continue }
            item.fields.append(.init(label: key, value: value, isConcealed: entry.protectedStringKeys.contains(key)))
        }
        if let otpField {
            item.fields.append(otpField)
        }

        let result = ExportedEntry(item: item, passkey: passkey)
        try refuseReferences(in: result)
        guard passkey != nil || item.logins.isEmpty == false || item.codes.isEmpty == false
            || item.notes.isEmpty == false || item.cards.isEmpty == false || item.fields.isEmpty == false
            || item.wifiNetworks.isEmpty == false
        else { throw Skip.empty }
        return result
    }

    /// The import refuses a `{REF:…}` too: resolved here it could reach into
    /// the recycle bin, and unresolved it means nothing to another app.
    private static func refuseReferences(in entry: ExportedEntry) throws {
        let item = entry.item
        var texts = [item.title] + item.urls + item.tags + item.notes
        texts += item.logins.flatMap { [$0.userName, $0.password] }
        texts += item.codes.flatMap { [$0.userName, $0.issuer] }
        texts += item.cards.flatMap {
            [$0.number, $0.holderName, $0.expiry, $0.verificationNumber, $0.pin, $0.cardType, $0.validFrom]
        }
        texts += item.fields.flatMap { [$0.label, $0.value] }
        texts += item.wifiNetworks.flatMap { [$0.ssid, $0.securityType, $0.passphrase] }
        if let passkey = entry.passkey {
            texts += [passkey.relyingPartyID, passkey.userName, passkey.userDisplayName]
        }
        if texts.contains(where: FieldReferenceResolver.containsReference) {
            throw Skip.fieldReference
        }
    }
}
