import CryptoKit
import KDBXKit
import OneTimeCodes
import XCTest
@testable import KeeForge

final class ItemExchangeTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    /// RFC 6238's SHA-1 test secret, `GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ` in Base32.
    private let codeSecret = Data("12345678901234567890".utf8)

    func testALoginWithItsCodeNoteAndWebsitesBecomesOneEntry() throws {
        let item = ExchangedItem(
            title: "Example Mail",
            urls: ["https://mail.example.com", " https://login.example.com ", ""],
            tags: ["Work", "work", " Mail "],
            logins: [.init(userName: "ada@example.com", password: "correct horse")],
            codes: [.init(secret: codeSecret, period: 60, digits: 8, algorithm: .sha256, userName: "ada", issuer: "Example")],
            notes: ["First line", "", "Second note"]
        )

        let preview = ItemImport.preview(of: [item])

        XCTAssertTrue(preview.skippedItems.isEmpty)
        let entry = try XCTUnwrap(preview.items.first)
        XCTAssertEqual(entry.title, "Example Mail")
        XCTAssertEqual(entry.detail, "https://mail.example.com")
        let draft = entry.draft
        XCTAssertEqual(draft.title, "Example Mail")
        XCTAssertEqual(draft.username, "ada@example.com")
        XCTAssertEqual(draft.password, "correct horse")
        XCTAssertEqual(draft.url, "https://mail.example.com")
        XCTAssertEqual(draft.notes, "First line\n\nSecond note")
        XCTAssertEqual(draft.tags, TagNormalizer.tags(from: ["Work", "work", " Mail "]))
        XCTAssertEqual(draft.customFields, ["KP2A_URL_1": "https://login.example.com"])
        XCTAssertEqual(draft.protectedCustomFieldKeys, [])
        let totp = try XCTUnwrap(draft.totpConfig)
        XCTAssertEqual(totp.secret, "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        XCTAssertEqual(totp.period, 60)
        XCTAssertEqual(totp.digits, 8)
        XCTAssertEqual(totp.algorithm, .sha256)
        let link = try XCTUnwrap(totp.otpauthURI)
        XCTAssertEqual(try OTPAuthURI(string: link).issuer, "Example")
        XCTAssertEqual(try OTPAuthURI(string: link).accountName, "ada")
    }

    func testACardUsesTheCreditCardTemplateFieldsAndProtectsItsSecrets() throws {
        let item = ExchangedItem(title: "Travel Card", cards: [.init(
            number: "4111111111111111", holderName: "Ada Example", expiry: "2030-04",
            verificationNumber: "123", pin: "9876", cardType: "Visa", validFrom: ""
        )])

        let draft = try XCTUnwrap(ItemImport.preview(of: [item]).items.first?.draft)

        XCTAssertEqual(draft.customFields, [
            "CardNumber": "4111111111111111", "CardHolderName": "Ada Example", "Expiry": "2030-04",
            "CVV": "123", "PIN": "9876", "CardType": "Visa",
        ])
        XCTAssertEqual(draft.customFieldOrder, ["CardNumber", "CardHolderName", "Expiry", "CVV", "PIN", "CardType"])
        XCTAssertEqual(draft.protectedCustomFieldKeys, ["CardNumber", "CVV", "PIN"])
        let template = Dictionary(uniqueKeysWithValues: EntryTemplate.creditCard.fields.map { ($0.key, $0.isProtected) })
        for (key, isProtected) in template {
            XCTAssertEqual(draft.protectedCustomFieldKeys?.contains(key), isProtected, key)
        }
        XCTAssertEqual(draft.username, "")
        XCTAssertEqual(draft.password, "")
    }

    func testCustomFieldsKeepTheirLabelsButNeverABuiltInName() throws {
        let item = ExchangedItem(title: "Fields", logins: [.init(userName: "ada", password: "pw")], fields: [
            .init(label: "Recovery Code", value: "abc", isConcealed: true),
            .init(label: "Account", value: "42", isConcealed: false),
            .init(label: "account", value: "43", isConcealed: false),
            .init(label: "Password", value: "shadow", isConcealed: true),
            .init(label: "otp", value: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP", isConcealed: false),
            .init(label: "TimeOtp-Secret-Base32", value: "JBSWY3DPEHPK3PXP", isConcealed: false),
            .init(label: PasskeyCredential.privateKeyPEMKey, value: "pem", isConcealed: true),
            .init(label: "kp2a_url_7", value: "https://elsewhere.example", isConcealed: false),
            .init(label: "  ", value: "unnamed", isConcealed: false),
            .init(label: "Empty", value: "", isConcealed: false),
        ])

        let draft = try XCTUnwrap(ItemImport.preview(of: [item]).items.first?.draft)

        XCTAssertEqual(draft.customFieldOrder, [
            "Recovery Code", "Account", "account 2", "Field Password", "Field otp",
            "Field TimeOtp-Secret-Base32", "Field \(PasskeyCredential.privateKeyPEMKey)", "Field kp2a_url_7", "Field",
        ])
        XCTAssertEqual(draft.customFields["Field Password"], "shadow")
        XCTAssertEqual(draft.password, "pw")
        XCTAssertEqual(draft.protectedCustomFieldKeys, [
            "Recovery Code", "Field Password", "Field \(PasskeyCredential.privateKeyPEMKey)",
        ])
        XCTAssertNil(draft.totpConfig)
        XCTAssertNil(draft.customFields["Empty"])
    }

    func testItemsKeePassCannotHoldAreSkippedWithTheReason() {
        let items = [
            ExchangedItem(title: "Two Logins", logins: [.init(userName: "a", password: "1"), .init(userName: "b", password: "2")]),
            ExchangedItem(title: "Two Codes", codes: [
                .init(secret: codeSecret, period: 30, digits: 6, algorithm: .sha1),
                .init(secret: codeSecret, period: 30, digits: 6, algorithm: .sha1),
            ]),
            ExchangedItem(title: "Ten Digits", codes: [.init(secret: codeSecret, period: 30, digits: 10, algorithm: .sha1)]),
            ExchangedItem(title: "No Period", codes: [.init(secret: codeSecret, period: 0, digits: 6, algorithm: .sha1)]),
            ExchangedItem(title: "No Secret", codes: [.init(secret: Data(), period: 30, digits: 6, algorithm: .sha1)]),
            ExchangedItem(title: "Unknown Hash", codes: [.init(secret: codeSecret, period: 30, digits: 6, algorithm: nil)]),
            ExchangedItem(title: "Reference", logins: [.init(userName: "{REF:U@I:0123}", password: "pw")]),
            ExchangedItem(title: "Field Reference", fields: [.init(label: "Hint", value: "{ref:p@t:Bank}", isConcealed: true)]),
            ExchangedItem(title: "Control", notes: ["bell\u{7}"]),
            ExchangedItem(title: "", logins: [.init()]),
        ]

        let preview = ItemImport.preview(of: items)

        XCTAssertTrue(preview.items.isEmpty)
        XCTAssertEqual(preview.skippedItems.map(\.reason), [
            .severalOfAKind, .severalOfAKind, .unsupportedVerificationCode, .unsupportedVerificationCode,
            .unsupportedVerificationCode, .unsupportedVerificationCode, .fieldReference, .fieldReference,
            .invalidText, .noLoginData,
        ])
        XCTAssertEqual(preview.skippedItems.first?.title, "Two Logins")
    }

    func testABlankTitleFallsBackToTheWebsiteThenTheUserName() {
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: " ", urls: ["https://example.com"], logins: [.init(userName: "ada", password: "pw")]),
            ExchangedItem(title: "", logins: [.init(userName: "ada", password: "pw")]),
            ExchangedItem(title: "", codes: [.init(secret: codeSecret, period: 30, digits: 6, algorithm: .sha1, userName: "bob")]),
        ])

        XCTAssertEqual(preview.items.map(\.title), ["https://example.com", "ada", ""])
        XCTAssertEqual(preview.items.map(\.draft.title), ["https://example.com", "ada", ""])
        XCTAssertEqual(preview.items.last?.draft.username, "bob", "the code's account names a login that has none")
        XCTAssertEqual(preview.items.map(\.detail), ["https://example.com", "ada", "bob"])
    }

    func testLikelyDuplicatesMatchWebsiteAndUserNameLikeTheFileImport() {
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: "A", urls: ["HTTPS://Example.com/Path"], logins: [.init(userName: "ada", password: "1")]),
            ExchangedItem(title: "B", urls: ["https://example.com/path"], logins: [.init(userName: "ada", password: "2")]),
            ExchangedItem(title: "Card", cards: [.init(number: "4111111111111111")]),
            ExchangedItem(title: "Card", cards: [.init(number: "5555555555554444")]),
        ])

        let duplicates = preview.likelyDuplicates(existing: .init(logins: [.init(title: "Anything", username: "ada", url: "https://example.com/Path")]))

        XCTAssertEqual(duplicates, [0, 3])
    }

    // MARK: - Wi-Fi networks and SSH keys

    func testAWiFiNetworkBecomesAnEntryWithItsPassphraseAsThePassword() throws {
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: "", wifiNetworks: [.init(
                ssid: "Home Network", securityType: "wpa3-personal", passphrase: "correct horse", isHidden: true
            )]),
            ExchangedItem(title: "Office", wifiNetworks: [.init(ssid: "Office")]),
        ])

        XCTAssertTrue(preview.skippedItems.isEmpty)
        let home = try XCTUnwrap(preview.items.first)
        XCTAssertEqual(home.title, "Home Network", "the network name names an item without a title")
        XCTAssertEqual(home.detail, "Home Network")
        XCTAssertEqual(home.identity, .wifiNetwork(ssid: "Home Network"))
        XCTAssertEqual(home.draft.password, "correct horse")
        XCTAssertEqual(home.draft.customFields, ["SSID": "Home Network", "SecurityType": "wpa3-personal", "Hidden": "true"])
        XCTAssertEqual(home.draft.customFieldOrder, ["SSID", "SecurityType", "Hidden"])
        XCTAssertEqual(home.draft.protectedCustomFieldKeys, [])
        let office = try XCTUnwrap(preview.items.last?.draft)
        XCTAssertEqual(office.customFields, ["SSID": "Office"], "an open, visible network stores only its name")
        XCTAssertEqual(office.password, "")
    }

    func testAWiFiNetworkAndALoginShareTheEntrysOnePassword() {
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: "Router", urls: ["http://192.168.1.1"], logins: [.init(userName: "admin")],
                          wifiNetworks: [.init(ssid: "Home", passphrase: "wifi")]),
            ExchangedItem(title: "Same", logins: [.init(userName: "ada", password: "wifi")],
                          wifiNetworks: [.init(ssid: "Home", passphrase: "wifi")]),
            ExchangedItem(title: "Two Passwords", logins: [.init(userName: "admin", password: "router")],
                          wifiNetworks: [.init(ssid: "Home", passphrase: "wifi")]),
            ExchangedItem(title: "Two Networks", wifiNetworks: [.init(ssid: "A"), .init(ssid: "B")]),
        ])

        XCTAssertEqual(preview.items.map(\.draft.password), ["wifi", "wifi"])
        XCTAssertEqual(preview.items.map(\.draft.username), ["admin", "ada"])
        XCTAssertEqual(preview.items.first?.detail, "http://192.168.1.1")
        XCTAssertEqual(preview.skippedItems.map(\.title), ["Two Passwords", "Two Networks"])
        XCTAssertEqual(preview.skippedItems.map(\.reason), [.severalOfAKind, .severalOfAKind])
    }

    func testAnSSHKeyBecomesAnEntryWithItsOpenSSHKeyFile() throws {
        let fixture = SSHKeyImportTestKeys.ed25519
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: "", sshKeys: [.init(privateKey: fixture.pkcs8, comment: "laptop@example.test")]),
        ])

        let item = try XCTUnwrap(preview.items.first)
        XCTAssertEqual(item.title, "laptop@example.test", "the key comment names an item without a title")
        XCTAssertEqual(item.identity, .sshKey(publicKeyBlob: fixture.publicKeyData))
        XCTAssertEqual(item.detail, try ImportedSSHKey(pkcs8: fixture.pkcs8, comment: "").fingerprint)
        XCTAssertEqual(item.draft.attachments?.count, 1)
        guard case .new(let name, let data)? = item.draft.attachments?.first else {
            return XCTFail("the key is a new attachment")
        }
        XCTAssertEqual(name, "id_ed25519")
        XCTAssertEqual(OpenSSHKeyFile.publicKeyBlob(of: data), fixture.publicKeyData)
        XCTAssertEqual(item.draft.password, "")
        XCTAssertTrue(item.draft.customFields.isEmpty)
    }

    func testSSHKeysTheAgentCannotUseAreSkippedWithTheirReason() {
        let ed25519 = SSHKeyImportTestKeys.ed25519.pkcs8
        var x25519 = ed25519
        x25519[11] = 0x6E
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: "X25519", sshKeys: [.init(privateKey: x25519)]),
            ExchangedItem(title: "Garbage", sshKeys: [.init(privateKey: Data([1, 2, 3]))]),
            ExchangedItem(title: "Two Keys", sshKeys: [.init(privateKey: ed25519), .init(privateKey: SSHKeyImportTestKeys.p256.pkcs8)]),
            ExchangedItem(title: "Bell", sshKeys: [.init(privateKey: ed25519, comment: "bell\u{7}")]),
        ])

        XCTAssertTrue(preview.items.isEmpty)
        XCTAssertEqual(preview.skippedItems.map(\.reason), [.unsupportedSSHKey, .unsupportedSSHKey, .severalOfAKind, .invalidText])
    }

    func testLikelyDuplicateNetworksMatchByNameAndKeysByPublicKey() {
        let keys = SSHKeyImportTestKeys.self
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: "Home", wifiNetworks: [.init(ssid: "Home", passphrase: "changed")]),
            ExchangedItem(title: "home", wifiNetworks: [.init(ssid: "home")]),
            ExchangedItem(title: "Office", wifiNetworks: [.init(ssid: "Office")]),
            ExchangedItem(title: "Office again", wifiNetworks: [.init(ssid: "Office")]),
            ExchangedItem(title: "Laptop", sshKeys: [.init(privateKey: keys.ed25519.pkcs8)]),
            ExchangedItem(title: "Server", sshKeys: [.init(privateKey: keys.p256.pkcs8)]),
            ExchangedItem(title: "Server copy", sshKeys: [.init(privateKey: keys.p256.pkcs8, comment: "other")]),
            ExchangedItem(title: "Home", logins: [.init(password: "pw")]),
        ])
        XCTAssertEqual(preview.items.count, 8)

        let duplicates = preview.likelyDuplicates(existing: .init(
            wifiNetworkNames: ["Home"],
            attachmentRefs: [0, 1, 1, 9],
            attachmentPool: BinaryPool(rawFields: [
                Data([0x01]) + Data("not a key".utf8), Data([0x01]) + Data(keys.ed25519OpenSSHFile.utf8),
            ])
        ))

        XCTAssertEqual(duplicates, [0, 3, 4, 6], "network names match exactly; a login is never matched against a network")
    }

    func testImportedNetworksAndKeysSurviveAWriteAndRead() throws {
        let preview = ItemImport.preview(of: [
            ExchangedItem(title: "Home", wifiNetworks: [.init(ssid: "Home", securityType: "wpa2-personal", passphrase: "wifi")]),
            ExchangedItem(title: "Server Key", sshKeys: [.init(privateKey: SSHKeyImportTestKeys.rsa2048.pkcs8, comment: "deploy")]),
        ])
        XCTAssertEqual(preview.items.count, 2)
        let root = KPGroup(name: "Root")
        let draft = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey, binaryPoolFields: [])
            .creatingEntries(preview.items.map(\.draft), inGroup: root.id)
        let compositeKey = KDBXCrypto.compositeKey(password: "item-exchange-test")

        let data = try KDBXWriter.write(
            rootGroup: draft.rootGroup,
            meta: draft.meta,
            compositeKey: compositeKey,
            freshHeader: KDBXContainerWriter.FreshHeaderConfiguration(
                cipher: .aes256CBC,
                kdfParameters: KDBXCompatibilitySupport.fastArgon2idParameters(),
                innerHeaderBinaryFields: draft.binaryPoolFields ?? []
            ),
            sessionKey: draft.writerSessionKey
        )
        let reread = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: compositeKey, sessionKey: sessionKey)

        let network = try XCTUnwrap(reread.rootGroup.entries.first { $0.title == "Home" })
        XCTAssertEqual(try network.password.decrypt(using: sessionKey), "wifi")
        XCTAssertEqual(network.customFields["SSID"], "Home")
        XCTAssertEqual(network.customFields["SecurityType"], "wpa2-personal")

        let server = try XCTUnwrap(reread.rootGroup.entries.first { $0.title == "Server Key" })
        let attachment = try XCTUnwrap(server.attachments.first)
        XCTAssertEqual(attachment.name, "id_rsa")
        let file = try XCTUnwrap(BinaryPool(rawFields: reread.header.innerHeaderBinaryFields)[attachment.ref]?.data)
        guard case .new(_, let imported)? = preview.items.last?.draft.attachments?.first else {
            return XCTFail("the key is a new attachment")
        }
        XCTAssertEqual(file, imported)
        XCTAssertEqual(OpenSSHKeyFile.publicKeyBlob(of: file), SSHKeyImportTestKeys.rsa2048.publicKeyData)
    }

    func testImportedEntriesSurviveAWriteAndReadAsOrdinaryKeePassFields() throws {
        let preview = ItemImport.preview(of: [
            ExchangedItem(
                title: "Example Mail", urls: ["https://mail.example.com", "https://login.example.com"],
                logins: [.init(userName: "ada", password: "correct horse")],
                codes: [.init(secret: codeSecret, period: 30, digits: 6, algorithm: .sha1)],
                fields: [.init(label: "Recovery Code", value: "abc", isConcealed: true)]
            ),
            ExchangedItem(title: "Travel Card", cards: [.init(number: "4111111111111111", holderName: "Ada", verificationNumber: "123")]),
        ])
        let root = KPGroup(name: "Root")
        let draft = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey)
            .creatingEntries(preview.items.map(\.draft), inGroup: root.id)
        let compositeKey = KDBXCrypto.compositeKey(password: "item-exchange-test")

        let data = try KDBXWriter.write(
            rootGroup: draft.rootGroup,
            meta: draft.meta,
            compositeKey: compositeKey,
            freshHeader: KDBXContainerWriter.FreshHeaderConfiguration(
                cipher: .aes256CBC,
                kdfParameters: KDBXCompatibilitySupport.fastArgon2idParameters(),
                innerHeaderBinaryFields: []
            ),
            sessionKey: draft.writerSessionKey
        )
        let reread = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: compositeKey, sessionKey: sessionKey)

        let mail = try XCTUnwrap(reread.rootGroup.entries.first { $0.title == "Example Mail" })
        XCTAssertEqual(mail.username, "ada")
        XCTAssertEqual(try mail.password.decrypt(using: sessionKey), "correct horse")
        XCTAssertEqual(mail.additionalURLs, ["https://login.example.com"])
        XCTAssertEqual(mail.customFields["Recovery Code"], "abc")
        XCTAssertTrue(mail.protectedStringKeys.contains("Recovery Code"))
        XCTAssertNotNil(mail.otpURL)
        let config = try XCTUnwrap(mail.totpConfig)
        XCTAssertEqual(try config.secret.decrypt(using: sessionKey), "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")

        let card = try XCTUnwrap(reread.rootGroup.entries.first { $0.title == "Travel Card" })
        XCTAssertEqual(card.customFields["CardNumber"], "4111111111111111")
        XCTAssertEqual(card.customFields["CardHolderName"], "Ada")
        XCTAssertEqual(card.protectedStringKeys.intersection(["CardNumber", "CardHolderName", "CVV"]), ["CardNumber", "CVV"])
    }
}
