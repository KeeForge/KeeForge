import Foundation
import KDBXXML
import OneTimeCodes

/// What another app handed over through the credential exchange: its
/// passkeys, its other items KeeForge maps onto entries, and how many
/// credentials of kinds it does not import, such as Wi-Fi networks.
struct ExchangedCredentialBatch: Sendable {
    let sourceName: String
    let passkeys: [ExchangedPasskey]
    let items: [ExchangedItem]
    let otherCredentialCount: Int
}

/// One exchanged item's credentials other than passkeys, without the system's
/// exchange types, so the mapping below runs and tests on every OS. Holds
/// plaintext secrets: keep a value only while the import screen is open.
struct ExchangedItem: Sendable, Equatable {
    struct Login: Sendable, Equatable {
        var userName = ""
        var password = ""
    }

    struct VerificationCode: Sendable, Equatable {
        var secret: Data
        var period: Int
        var digits: Int
        /// nil for a hash a later system reports that KeeForge does not know.
        var algorithm: TOTPAlgorithm?
        var userName = ""
        var issuer = ""
    }

    struct Card: Sendable, Equatable {
        var number = ""
        var holderName = ""
        var expiry = ""
        var verificationNumber = ""
        var pin = ""
        var cardType = ""
        var validFrom = ""
    }

    struct Field: Sendable, Equatable {
        var label: String
        var value: String
        var isConcealed: Bool
    }

    var title: String
    var urls: [String] = []
    var tags: [String] = []
    var logins: [Login] = []
    var codes: [VerificationCode] = []
    var notes: [String] = []
    var cards: [Card] = []
    var fields: [Field] = []
}

/// Items received from another app, read into entries before anything
/// touches the database. Holds plaintext secrets: keep it only as long as the
/// import screen is open.
struct ItemImportPreview: Sendable {
    struct Item: Sendable, Equatable {
        let title: String
        /// The website, or the user name when there is none, as the list shows it.
        let detail: String
        let draft: EntryDraftPayload
    }

    struct SkippedItem: Sendable, Equatable {
        let title: String
        let reason: SkipReason
    }

    enum SkipReason: Sendable, Equatable {
        /// An entry holds one password, one verification code and one card.
        case severalOfAKind
        /// A verification code KeeForge cannot generate codes for.
        case unsupportedVerificationCode
        /// Text a KeePass file cannot store, such as a control character.
        case invalidText
        case noLoginData
        /// Fills resolve `{REF:…}` against the whole database, so values from
        /// another app never carry one.
        case fieldReference
    }

    let items: [Item]
    let skippedItems: [SkippedItem]

    /// Indices of `items` that look like a login the database already holds,
    /// or one an earlier item of the same export already adds.
    func likelyDuplicates(existing: [PasswordImport.LoginIdentity]) -> Set<Int> {
        PasswordImport.likelyDuplicates(items.map { PasswordImport.LoginIdentity($0.draft) }, existing: existing)
    }
}

enum ItemImport {
    /// The Credit Card template's fields, in its order, then the two it lacks.
    private static let cardFieldKeys = (
        number: "CardNumber", holderName: "CardHolderName", expiry: "Expiry",
        verificationNumber: "CVV", pin: "PIN", cardType: "CardType", validFrom: "ValidFrom"
    )

    /// Names a KeePass reader gives a meaning to, compared without case: a
    /// field from another app under one of them would turn into a password,
    /// verification code, passkey or website no check here has looked at.
    private static let reservedFieldNames: Set<String> = Set(
        (["Title", "UserName", "Password", "URL", "Notes", "otp", "TOTP Seed", "TOTP Settings"]
            + Array(PasskeyCredential.allFieldKeys)).map { $0.lowercased() }
    )
    private static let reservedFieldPrefixes = ["timeotp-", "hmacotp-", "kp2a_url", "kpex_", "kpxc_"]

    static func preview(of items: [ExchangedItem]) -> ItemImportPreview {
        var previewItems: [ItemImportPreview.Item] = []
        var skipped: [ItemImportPreview.SkippedItem] = []
        for item in items {
            let title = displayTitle(of: item)
            switch draft(for: item, title: title) {
            case .success(let draft):
                previewItems.append(.init(title: title, detail: draft.url.isEmpty ? draft.username : draft.url, draft: draft))
            case .failure(let reason):
                skipped.append(.init(title: title, reason: reason.reason))
            }
        }
        return ItemImportPreview(items: previewItems, skippedItems: skipped)
    }

    private struct Refusal: Error {
        let reason: ItemImportPreview.SkipReason
    }

    private static func draft(for item: ExchangedItem, title: String) -> Result<EntryDraftPayload, Refusal> {
        guard item.logins.count <= 1, item.codes.count <= 1, item.cards.count <= 1 else {
            return .failure(Refusal(reason: .severalOfAKind))
        }
        let login = item.logins.first ?? ExchangedItem.Login()
        let urls = trimmedURLs(of: item)

        var draft = EntryDraftPayload(
            title: title,
            username: login.userName.isEmpty ? (item.codes.first?.userName ?? "") : login.userName,
            password: login.password,
            url: urls.first ?? "",
            notes: item.notes.filter { $0.isEmpty == false }.joined(separator: "\n\n"),
            tags: TagNormalizer.tags(from: item.tags)
        )

        var fields = FieldList()
        for (index, url) in urls.dropFirst().enumerated() {
            fields.append(key: "\(EntryEditViewModel.additionalURLKeyPrefix)\(index + 1)", value: url, isProtected: false)
        }
        if let card = item.cards.first {
            let keys = cardFieldKeys
            fields.append(key: keys.number, value: card.number, isProtected: true)
            fields.append(key: keys.holderName, value: card.holderName, isProtected: false)
            fields.append(key: keys.expiry, value: card.expiry, isProtected: false)
            fields.append(key: keys.verificationNumber, value: card.verificationNumber, isProtected: true)
            fields.append(key: keys.pin, value: card.pin, isProtected: true)
            fields.append(key: keys.cardType, value: card.cardType, isProtected: false)
            fields.append(key: keys.validFrom, value: card.validFrom, isProtected: false)
        }
        for field in item.fields {
            fields.append(key: fields.availableKey(for: field.label, isReserved: isReservedFieldName),
                          value: field.value, isProtected: field.isConcealed)
        }
        draft.customFields = fields.values
        draft.customFieldOrder = fields.order
        draft.protectedCustomFieldKeys = fields.protectedKeys

        if let code = item.codes.first {
            guard let algorithm = code.algorithm,
                  let uri = try? OTPAuthURI(string: otpAuthLink(for: code, algorithm: algorithm)) else {
                return .failure(Refusal(reason: .unsupportedVerificationCode))
            }
            draft.totpConfig = EntryDraftPayload.TOTPConfiguration(
                secret: uri.secret,
                period: uri.period,
                digits: uri.digits,
                algorithm: uri.algorithm,
                otpauthURI: uri.rawURI
            )
        }

        let texts = [draft.title, draft.username, draft.password, draft.url, draft.notes]
            + draft.tags + Array(draft.customFields.keys) + Array(draft.customFields.values)
            + [draft.totpConfig?.otpauthURI ?? ""]
        if texts.contains(where: FieldReferenceResolver.containsReference) {
            return .failure(Refusal(reason: .fieldReference))
        }
        guard texts.allSatisfy({ (try? KDBXDocument.validate(text: $0)) != nil }) else {
            return .failure(Refusal(reason: .invalidText))
        }
        let hasLoginData = draft.totpConfig != nil || draft.customFields.isEmpty == false
            || [draft.title, draft.username, draft.password, draft.url, draft.notes].contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
        guard hasLoginData else {
            return .failure(Refusal(reason: .noLoginData))
        }
        return .success(draft)
    }

    /// Goes through the same `otpauth` parser as a scanned code, so an
    /// imported code meets the same limits and is stored the same way.
    private static func otpAuthLink(for code: ExchangedItem.VerificationCode, algorithm: TOTPAlgorithm) -> String {
        let issuer = code.issuer.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = code.userName.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents()
        components.scheme = "otpauth"
        components.host = "totp"
        components.path = "/" + [issuer, account].filter { $0.isEmpty == false }.joined(separator: ":")
        var query = [
            URLQueryItem(name: "secret", value: Base32.encode(code.secret)),
            URLQueryItem(name: "period", value: String(code.period)),
            URLQueryItem(name: "digits", value: String(code.digits)),
            URLQueryItem(name: "algorithm", value: algorithm.rawValue),
        ]
        if issuer.isEmpty == false {
            query.append(URLQueryItem(name: "issuer", value: issuer))
        }
        components.queryItems = query
        return components.string ?? ""
    }

    private static func isReservedFieldName(_ name: String) -> Bool {
        let lowercased = name.lowercased()
        return reservedFieldNames.contains(lowercased) || reservedFieldPrefixes.contains { lowercased.hasPrefix($0) }
    }

    /// The item's title, or its first website or user name when it has none.
    private static func displayTitle(of item: ExchangedItem) -> String {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty == false { return title }
        return trimmedURLs(of: item).first ?? item.logins.first?.userName ?? ""
    }

    private static func trimmedURLs(of item: ExchangedItem) -> [String] {
        item.urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.isEmpty == false }
    }

    /// Custom fields in the order they are added, with unique names. Empty
    /// values are left out, as the editor writes no empty template field.
    private struct FieldList {
        private(set) var values: [String: String] = [:]
        private(set) var order: [String] = []
        private(set) var protectedKeys: Set<String> = []
        private var usedNames: Set<String> = []

        mutating func append(key: String, value: String, isProtected: Bool) {
            guard value.isEmpty == false else { return }
            values[key] = value
            order.append(key)
            usedNames.insert(key.lowercased())
            if isProtected {
                protectedKeys.insert(key)
            }
        }

        /// The label itself when it is free; otherwise a name that keeps the
        /// label readable but no reader takes for a built-in field.
        func availableKey(for label: String, isReserved: (String) -> Bool) -> String {
            var base = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty {
                base = "Field"
            } else if isReserved(base) {
                base = "Field " + base
            }
            var candidate = base
            var number = 2
            while usedNames.contains(candidate.lowercased()) {
                candidate = "\(base) \(number)"
                number += 1
            }
            return candidate
        }
    }
}
