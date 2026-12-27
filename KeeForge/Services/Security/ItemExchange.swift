import Foundation
import KDBXXML
import OneTimeCodes

/// What another app handed over through the credential exchange: its
/// passkeys, its other items KeeForge maps onto entries, and how many
/// credentials of kinds it does not import, such as addresses.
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

    struct WiFiNetwork: Sendable, Equatable {
        var ssid = ""
        /// The Credential Exchange Format's name, such as `wpa2-personal`.
        var securityType = ""
        var passphrase = ""
        var isHidden = false
    }

    struct SSHKey: Sendable, Equatable {
        /// Unencrypted PKCS #8, as the Credential Exchange Format carries it.
        var privateKey: Data
        var comment = ""
    }

    var title: String
    var urls: [String] = []
    var tags: [String] = []
    var logins: [Login] = []
    var codes: [VerificationCode] = []
    var notes: [String] = []
    var cards: [Card] = []
    var fields: [Field] = []
    var wifiNetworks: [WiFiNetwork] = []
    var sshKeys: [SSHKey] = []
}

/// Items received from another app, read into entries before anything
/// touches the database. Holds plaintext secrets: keep it only as long as the
/// import screen is open.
struct ItemImportPreview: Sendable {
    struct Item: Sendable, Equatable {
        let title: String
        /// The website, network name or key fingerprint, or the user name when
        /// there is none, as the list shows it.
        let detail: String
        let draft: EntryDraftPayload
        let identity: Identity
    }

    /// What decides whether an item repeats an entry the database holds.
    enum Identity: Sendable, Equatable {
        /// Website and user name, as for a password import.
        case login
        /// The network name alone: a changed passphrase is still the same network.
        case wifiNetwork(ssid: String)
        case sshKey(publicKeyBlob: Data)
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
        /// An SSH key the Mac SSH agent cannot sign with, or no working key.
        case unsupportedSSHKey
    }

    let items: [Item]
    let skippedItems: [SkippedItem]

    /// Indices of `items` that look like an entry the database already holds,
    /// or like one an earlier item of the same export already adds. A Wi-Fi
    /// network matches by name and an SSH key by its public key; any other
    /// item by website and user name.
    func likelyDuplicates(existing: ItemImportDuplicateCandidates) -> Set<Int> {
        var networks = Set(existing.wifiNetworkNames)
        var keys = existing.sshPublicKeyBlobs
        var logins: [(index: Int, identity: PasswordImport.LoginIdentity)] = []
        var duplicates: Set<Int> = []
        for (index, item) in items.enumerated() {
            switch item.identity {
            case .wifiNetwork(let ssid):
                if networks.insert(ssid).inserted == false { duplicates.insert(index) }
            case .sshKey(let publicKeyBlob):
                if keys.insert(publicKeyBlob).inserted == false { duplicates.insert(index) }
            case .login:
                logins.append((index, PasswordImport.LoginIdentity(item.draft)))
            }
        }
        let loginDuplicates = PasswordImport.likelyDuplicates(logins.map(\.identity), existing: existing.logins)
        duplicates.formUnion(loginDuplicates.map { logins[$0].index })
        return duplicates
    }
}

/// What the database already holds that an imported item may repeat, taken
/// from every entry outside the recycle bin.
struct ItemImportDuplicateCandidates: Sendable {
    var logins: [PasswordImport.LoginIdentity] = []
    var wifiNetworkNames: [String] = []
    var attachmentRefs: [Int] = []
    var attachmentPool: BinaryPool?

    /// Public keys of the attachments that are OpenSSH key files. Reads their
    /// bytes, private keys included: call it off the main actor.
    var sshPublicKeyBlobs: Set<Data> {
        guard let attachmentPool else { return [] }
        return Set(Set(attachmentRefs).compactMap { ref in
            // The size check comes first: decoding a pool item copies its bytes.
            guard attachmentPool.rawFields.indices.contains(ref),
                  attachmentPool.rawFields[ref].count <= OpenSSHKeyFile.maximumFileLength + 1,
                  let file = attachmentPool[ref]?.data
            else { return nil }
            return OpenSSHKeyFile.publicKeyBlob(of: file)
        })
    }
}

enum ItemImport {
    /// The Credit Card template's fields, in its order, then the two it lacks.
    private static let cardFieldKeys = (
        number: "CardNumber", holderName: "CardHolderName", expiry: "Expiry",
        verificationNumber: "CVV", pin: "PIN", cardType: "CardType", validFrom: "ValidFrom"
    )
    /// A Wi-Fi network's fields; its passphrase is the entry's password.
    static let wifiFieldKeys = (ssid: "SSID", securityType: "SecurityType", hidden: "Hidden")
    static let wifiHiddenValue = "true"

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
            case .success(let prepared):
                previewItems.append(prepared)
            case .failure(let reason):
                skipped.append(.init(title: title, reason: reason.reason))
            }
        }
        return ItemImportPreview(items: previewItems, skippedItems: skipped)
    }

    private struct Refusal: Error {
        let reason: ItemImportPreview.SkipReason
    }

    private static func draft(for item: ExchangedItem, title: String) -> Result<ItemImportPreview.Item, Refusal> {
        guard item.logins.count <= 1, item.codes.count <= 1, item.cards.count <= 1,
              item.wifiNetworks.count <= 1, item.sshKeys.count <= 1 else {
            return .failure(Refusal(reason: .severalOfAKind))
        }
        let login = item.logins.first ?? ExchangedItem.Login()
        let network = item.wifiNetworks.first
        let passphrase = network?.passphrase ?? ""
        // The entry has one password: a network's passphrase or a login's.
        guard passphrase.isEmpty || login.password.isEmpty || passphrase == login.password else {
            return .failure(Refusal(reason: .severalOfAKind))
        }
        let urls = trimmedURLs(of: item)

        var draft = EntryDraftPayload(
            title: title,
            username: login.userName.isEmpty ? (item.codes.first?.userName ?? "") : login.userName,
            password: login.password.isEmpty ? passphrase : login.password,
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
        if let network {
            let keys = wifiFieldKeys
            fields.append(key: keys.ssid, value: network.ssid, isProtected: false)
            fields.append(key: keys.securityType, value: network.securityType, isProtected: false)
            fields.append(key: keys.hidden, value: network.isHidden ? wifiHiddenValue : "", isProtected: false)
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

        var identity = ItemImportPreview.Identity.login
        var keyFingerprint = ""
        if let key = item.sshKeys.first {
            guard let imported = try? ImportedSSHKey(pkcs8: key.privateKey, comment: key.comment) else {
                return .failure(Refusal(reason: .unsupportedSSHKey))
            }
            draft.attachments = [.new(name: imported.fileName, data: imported.privateKeyFile)]
            identity = .sshKey(publicKeyBlob: imported.publicKeyBlob)
            keyFingerprint = imported.fingerprint
        } else if let network, network.ssid.isEmpty == false {
            identity = .wifiNetwork(ssid: network.ssid)
        }

        let texts = [draft.title, draft.username, draft.password, draft.url, draft.notes]
            + draft.tags + Array(draft.customFields.keys) + Array(draft.customFields.values)
            + [draft.totpConfig?.otpauthURI ?? "", item.sshKeys.first?.comment ?? ""]
        if texts.contains(where: FieldReferenceResolver.containsReference) {
            return .failure(Refusal(reason: .fieldReference))
        }
        guard texts.allSatisfy({ (try? KDBXDocument.validate(text: $0)) != nil }) else {
            return .failure(Refusal(reason: .invalidText))
        }
        let hasLoginData = draft.totpConfig != nil || draft.customFields.isEmpty == false
            || draft.attachments?.isEmpty == false
            || [draft.title, draft.username, draft.password, draft.url, draft.notes].contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
        guard hasLoginData else {
            return .failure(Refusal(reason: .noLoginData))
        }
        let detail = [draft.url, draft.username, network?.ssid ?? "", keyFingerprint].first { $0.isEmpty == false } ?? ""
        return .success(ItemImportPreview.Item(title: title, detail: detail, draft: draft, identity: identity))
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

    /// The item's title; when it has none, its first website, user name,
    /// network name or key comment.
    private static func displayTitle(of item: ExchangedItem) -> String {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty == false { return title }
        let candidates = trimmedURLs(of: item) + item.logins.map(\.userName)
            + item.wifiNetworks.map(\.ssid) + item.sshKeys.map(\.comment)
        return candidates.first { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false } ?? ""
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
