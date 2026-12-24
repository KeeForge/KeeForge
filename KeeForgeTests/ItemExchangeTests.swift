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

        let duplicates = preview.likelyDuplicates(existing: [.init(title: "Anything", username: "ada", url: "https://example.com/Path")])

        XCTAssertEqual(duplicates, [0, 3])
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
