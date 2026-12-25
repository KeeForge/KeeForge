import AuthenticationServices
import CryptoKit
import KDBXKit
import OneTimeCodes
import XCTest
@testable import KeeForge

final class CredentialExportTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    /// RFC 6238's SHA-1 test secret, `GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ` in Base32.
    private let codeSecret = Data("12345678901234567890".utf8)

    // MARK: - Round trip

    func testExportedEntriesImportBackIntoTheSameFields() throws {
        let items = [
            ExchangedItem(
                title: "Example Mail",
                urls: ["https://mail.example.com", "https://login.example.com", "https://example.org"],
                tags: ["Mail", "Work"],
                logins: [.init(userName: "ada@example.com", password: "correct horse")],
                codes: [.init(secret: codeSecret, period: 60, digits: 8, algorithm: .sha256, userName: "ada", issuer: "Example")],
                notes: ["First line\nSecond line"],
                fields: [
                    .init(label: "Recovery Code", value: "abc", isConcealed: true),
                    .init(label: "Account", value: "42", isConcealed: false),
                ]
            ),
            ExchangedItem(title: "Travel Card", cards: [.init(
                number: "4111111111111111", holderName: "Ada Example", expiry: "2030-04",
                verificationNumber: "123", pin: "9876", cardType: "Visa", validFrom: "2026-04"
            )]),
            ExchangedItem(title: "Server", fields: [.init(label: "Root Password", value: "hunter2", isConcealed: true)]),
            ExchangedItem(title: "Recipe", notes: ["Flour, water, salt"]),
            ExchangedItem(title: "Code only", codes: [.init(secret: codeSecret, period: 30, digits: 6, algorithm: .sha1)]),
            ExchangedItem(title: "Website only", urls: ["https://example.net"], logins: [.init()]),
            ExchangedItem(title: "Home", wifiNetworks: [.init(
                ssid: "Home", securityType: "wpa2-personal", passphrase: "wifi pass", isHidden: true
            )]),
            ExchangedItem(title: "Router", urls: ["http://192.168.1.1"], logins: [.init(userName: "admin")],
                          wifiNetworks: [.init(ssid: "Office", passphrase: "office pass")]),
        ]
        let original = ItemImport.preview(of: items)
        XCTAssertTrue(original.skippedItems.isEmpty)
        let entries = try writtenAndRead(original.items.map(\.draft))

        let payload = CredentialExport.payload(from: entries, scope: .everything, sessionKey: sessionKey)

        XCTAssertEqual(payload.entries.count, items.count)
        XCTAssertEqual([payload.fieldReferenceCount, payload.unreadableCount, payload.emptyCount], [0, 0, 0])
        XCTAssertTrue(payload.entries.allSatisfy { $0.passkey == nil })
        let reimported = ItemImport.preview(of: try throughTheSystemTypes(payload.entries).items)
        XCTAssertTrue(reimported.skippedItems.isEmpty)
        XCTAssertEqual(reimported.items.map(\.draft), original.items.map(\.draft))
    }

    func testAPasskeyEntryWithAPasswordExportsBothAndImportsAsAPasskeyAndALogin() throws {
        let key = P256.Signing.PrivateKey()
        let passkey = makePasskey(key: key)
        var draft = try XCTUnwrap(PasskeyImport.preview(of: batch([passkey]), existing: []).items.first?.draft)
        draft.password = "fallback password"
        draft.notes = "Recovery codes are in the safe"
        let entry = try XCTUnwrap(writtenAndRead([draft]).first)

        let exported = try XCTUnwrap(CredentialExport.payload(from: [entry], scope: .everything, sessionKey: sessionKey)
            .entries.first)

        XCTAssertEqual(exported.passkey?.privateKey, key.derRepresentation)
        XCTAssertEqual(exported.item.urls, ["https://example.com"])
        XCTAssertEqual(exported.item.logins, [.init(userName: "alice@example.com", password: "fallback password")])
        XCTAssertEqual(exported.item.notes, ["Recovery codes are in the safe"])
        XCTAssertTrue(exported.item.fields.isEmpty, "passkey fields travel only as the passkey")
        let read = try throughTheSystemTypes([exported])
        XCTAssertEqual(PasskeyImport.preview(of: read, existing: []).items.count, 1)
        let login = try XCTUnwrap(ItemImport.preview(of: read.items).items.first?.draft)
        XCTAssertEqual(login.password, "fallback password")
        XCTAssertEqual(login.url, "https://example.com")
    }

    func testAPasskeyEntryWithoutAPasswordExportsOnlyItsPasskey() throws {
        let entries = try makeEntries(drafts: PasskeyImport.preview(of: batch([makePasskey()]), existing: []).items.map(\.draft))

        let exported = try XCTUnwrap(CredentialExport.payload(from: entries, scope: .everything, sessionKey: sessionKey)
            .entries.first)

        XCTAssertNotNil(exported.passkey)
        XCTAssertTrue(exported.item.logins.isEmpty)
        XCTAssertTrue(ItemImport.preview(of: try throughTheSystemTypes([exported]).items).items.isEmpty,
                      "no second entry for the passkey's own user name and website")
    }

    func testAPasskeyEntryKeepsItsOwnUserNameWithoutAPassword() throws {
        var draft = try XCTUnwrap(PasskeyImport.preview(of: batch([makePasskey()]), existing: []).items.first?.draft)
        draft.username = "ada"
        let entry = try XCTUnwrap(makeEntries(drafts: [draft]).first)

        let exported = try XCTUnwrap(CredentialExport.payload(from: [entry], scope: .everything, sessionKey: sessionKey)
            .entries.first)

        XCTAssertEqual(exported.passkey?.userName, "alice@example.com")
        XCTAssertEqual(exported.item.logins, [.init(userName: "ada", password: "")])
        XCTAssertEqual(ItemImport.preview(of: try throughTheSystemTypes([exported]).items).items.map(\.draft.username), ["ada"])
    }

    func testAnEntryWithANetworkNameExportsAsAWiFiNetworkWithItsPassword() throws {
        let entry = KPEntry(
            title: "Home", password: try seal("wifi pass"),
            customFields: ["SSID": "Home", "SecurityType": "wpa3-personal", "Hidden": "TRUE", "Floor": "2"],
            customFieldOrder: ["SSID", "SecurityType", "Hidden", "Floor"]
        )

        let exported = try XCTUnwrap(CredentialExport.payload(from: [entry], scope: .everything, sessionKey: sessionKey)
            .entries.first)

        XCTAssertEqual(exported.item.wifiNetworks, [.init(ssid: "Home", securityType: "wpa3-personal",
                                                          passphrase: "wifi pass", isHidden: true)])
        XCTAssertTrue(exported.item.logins.isEmpty, "the password travels once, as the passphrase")
        XCTAssertEqual(exported.item.fields, [.init(label: "Floor", value: "2", isConcealed: false)])
    }

    // MARK: - What is left out

    func testSSHKeysNeverLeaveWithTheirEntry() throws {
        let key = KPAttachment(name: "id_ed25519", ref: 0)
        let entries = [
            KPEntry(title: "Server", username: "deploy", password: try seal("pw"), attachments: [key]),
            KPEntry(title: "Key only", attachments: [key]),
        ]

        let payload = CredentialExport.payload(from: entries, scope: .everything, sessionKey: sessionKey)

        XCTAssertEqual(payload.entries, [ExportedEntry(item: ExchangedItem(
            title: "Server", logins: [.init(userName: "deploy", password: "pw")]
        ))])
        XCTAssertEqual(payload.emptyCount, 1)
    }

    func testEntriesWithAFieldReferenceAreSkippedAndCounted() throws {
        let entries = [
            KPEntry(title: "Password", username: "ada", password: try seal("{REF:P@I:0123456789ABCDEF0123456789ABCDEF}")),
            KPEntry(title: "Field", customFields: ["Hint": "{ref:u@t:Bank}"], customFieldOrder: ["Hint"]),
            KPEntry(title: "Notes", notes: "See {REF:N@T:Other}"),
            KPEntry(title: "Plain", username: "bob", password: try seal("pw")),
        ]

        let payload = CredentialExport.payload(from: entries, scope: .everything, sessionKey: sessionKey)

        XCTAssertEqual(payload.entries.map(\.item.title), ["Plain"])
        XCTAssertEqual(payload.fieldReferenceCount, 3)
    }

    func testEntriesThatCannotBeReadOrHoldNothingAreCounted() throws {
        let otherKey = SymmetricKey(size: .bits256)
        let undecodableCode = TOTPConfig(secret: try seal("not base32 !"))
        let entries = [
            KPEntry(title: "Other session", username: "ada", password: try EncryptedValue.encrypt("pw", using: otherKey)),
            KPEntry(title: "Bad code", username: "ada", totpConfig: undecodableCode),
            KPEntry(title: "Title only"),
            KPEntry(title: "Blank field", customFields: ["Empty": ""], customFieldOrder: ["Empty"]),
            KPEntry(title: "Login", username: "ada"),
        ]

        let payload = CredentialExport.payload(from: entries, scope: .everything, sessionKey: sessionKey)

        XCTAssertEqual(payload.entries.map(\.item.title), ["Login"])
        XCTAssertEqual(payload.unreadableCount, 2)
        XCTAssertEqual(payload.emptyCount, 2)
    }

    // MARK: - Mapping

    func testOnlyCardFieldsMakeACardSoOtherTemplatesKeepTheirPINAndExpiry() throws {
        let card = KPEntry(title: "Card", customFields: ["CardNumber": "4111111111111111", "PIN": "1234", "Expiry": "12/27",
                                                         "Bank": "Example Bank"],
                           customFieldOrder: ["CardNumber", "PIN", "Expiry", "Bank"],
                           protectedStringKeys: ["CardNumber", "PIN"])
        let account = KPEntry(title: "Account", customFields: ["IBAN": "DE00 0000", "PIN": "4321"],
                              customFieldOrder: ["IBAN", "PIN"], protectedStringKeys: ["IBAN", "PIN"])

        let items = CredentialExport.payload(from: [card, account], scope: .everything, sessionKey: sessionKey).entries.map(\.item)

        XCTAssertEqual(items.first?.cards, [.init(number: "4111111111111111", expiry: "12/27", pin: "1234")])
        XCTAssertEqual(items.first?.fields, [.init(label: "Bank", value: "Example Bank", isConcealed: false)])
        XCTAssertEqual(items.last?.cards, [])
        XCTAssertEqual(items.last?.fields, [
            .init(label: "IBAN", value: "DE00 0000", isConcealed: true),
            .init(label: "PIN", value: "4321", isConcealed: true),
        ])
    }

    func testCodesStoredTheKeePassWaysExportTheirSecret() throws {
        let timeOtp = KPEntry(title: "KeePass", totpConfig: TOTPConfig(
            secret: try seal("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), period: 45, digits: 7, algorithm: .sha512
        ))
        let keeOTPQuery = "key=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&step=30&size=8"
        let keeOTP = KPEntry(title: "KeeOTP", totpConfig: TOTPConfig(
            secret: try seal("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"),
            decodedSecret: try EncryptedValue.encrypt(codeSecret, using: sessionKey),
            keeOTPSource: KeeOTPSource(fieldName: "otp", rawQuery: keeOTPQuery), digits: 8
        ), otpURL: keeOTPQuery)

        let items = CredentialExport.payload(from: [timeOtp, keeOTP], scope: .everything, sessionKey: sessionKey).entries.map(\.item)

        XCTAssertEqual(items.map(\.codes), [
            [.init(secret: codeSecret, period: 45, digits: 7, algorithm: .sha512)],
            [.init(secret: codeSecret, period: 30, digits: 8, algorithm: .sha1)],
        ])
        XCTAssertTrue(items.allSatisfy { $0.fields.isEmpty })
    }

    func testAnOTPValueTheFormatCannotDescribeTravelsAsAField() throws {
        let steam = "otpauth://totp/Steam:ada?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&encoder=steam"
        let steamEntry = KPEntry(title: "Steam", totpConfig: TOTPConfig(secret: try seal("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")),
                                 otpURL: steam, protectedStringKeys: ["otp"])
        let strayOTP = KPEntry(title: "Both", totpConfig: TOTPConfig(secret: try seal("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")),
                               otpURL: "written by hand")

        let items = CredentialExport.payload(from: [steamEntry, strayOTP], scope: .everything, sessionKey: sessionKey)
            .entries.map(\.item)

        XCTAssertEqual(items.first?.codes, [])
        XCTAssertEqual(items.first?.fields, [.init(label: "otp", value: steam, isConcealed: true)])
        XCTAssertEqual(items.last?.codes.count, 1, "the TimeOtp code still exports")
        XCTAssertEqual(items.last?.fields, [.init(label: "otp", value: "written by hand", isConcealed: false)])
        let draft = try XCTUnwrap(ItemImport.preview(of: [try XCTUnwrap(items.first)]).items.first?.draft)
        XCTAssertNil(draft.totpConfig)
        XCTAssertEqual(draft.customFields["Field otp"], steam)
    }

    func testWebsitesAURLCannotCarryKeepTheirValueAsAField() throws {
        let entry = KPEntry(title: "Odd", url: "not a url", customFields: [
            "KP2A_URL_1": "https://example.com", "KP2A_URL_2": "also not one", "KP2A_URL_3": "https://hidden.example",
        ], customFieldOrder: ["KP2A_URL_1", "KP2A_URL_2", "KP2A_URL_3"], protectedStringKeys: ["KP2A_URL_3"])

        let item = try XCTUnwrap(CredentialExport.payload(from: [entry], scope: .everything, sessionKey: sessionKey).entries.first?.item)

        XCTAssertEqual(item.urls, ["https://example.com"])
        XCTAssertEqual(item.fields, [
            .init(label: "URL", value: "not a url", isConcealed: false),
            .init(label: "KP2A_URL_2", value: "also not one", isConcealed: false),
            .init(label: "KP2A_URL_3", value: "https://hidden.example", isConcealed: true),
        ])
    }

    func testAProtectedURLTravelsConcealedAndNeverAsAWebsite() throws {
        let entry = KPEntry(title: "Hidden", username: "ada", password: try seal("pw"), url: "https://hidden.example",
                            customFields: ["KP2A_URL_1": "https://shown.example"], customFieldOrder: ["KP2A_URL_1"],
                            protectedStringKeys: ["URL"])

        let item = try XCTUnwrap(CredentialExport.payload(from: [entry], scope: .everything, sessionKey: sessionKey).entries.first?.item)

        XCTAssertEqual(item.urls, ["https://shown.example"])
        XCTAssertEqual(item.fields, [.init(label: "URL", value: "https://hidden.example", isConcealed: true)])
        let reimported = try XCTUnwrap(ItemImport.preview(of: try throughTheSystemTypes([.init(item: item)]).items).items.first?.draft)
        XCTAssertEqual(reimported.url, "https://shown.example")
        XCTAssertEqual(reimported.customFields["Field URL"], "https://hidden.example")
        XCTAssertEqual(reimported.protectedCustomFieldKeys?.contains("Field URL"), true)
    }

    func testNothingInAnExportedEntrySaysWhichDatabaseItCameFrom() throws {
        let entry = KPEntry(title: "Login", username: "ada", password: try seal("pw"), iconID: 12,
                            creationTime: Date(timeIntervalSince1970: 1), lastModificationTime: Date(timeIntervalSince1970: 2),
                            history: [KPEntry(title: "Old", password: try seal("old password"))])

        let exported = try XCTUnwrap(CredentialExport.payload(from: [entry], scope: .everything, sessionKey: sessionKey).entries.first)

        XCTAssertEqual(exported, ExportedEntry(item: ExchangedItem(title: "Login", logins: [.init(userName: "ada", password: "pw")])),
                       "no history, icon or dates")
    }

    // MARK: - Helpers

    private func seal(_ value: String) throws -> EncryptedValue {
        try EncryptedValue.encrypt(value, using: sessionKey)
    }

    private func makePasskey(key: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) -> ExchangedPasskey {
        ExchangedPasskey(
            itemTitle: "Example", relyingPartyID: "example.com", userName: "alice@example.com", userDisplayName: "Alice",
            credentialID: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
            userHandle: Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            privateKey: key.derRepresentation
        )
    }

    private func batch(_ passkeys: [ExchangedPasskey], items: [ExchangedItem] = []) -> ExchangedCredentialBatch {
        ExchangedCredentialBatch(sourceName: "Other App", passkeys: passkeys, items: items, otherCredentialCount: 0)
    }

    /// What the receiving app reads: through the system's exchange types where
    /// this OS can read them back, as they are otherwise.
    private func throughTheSystemTypes(_ entries: [ExportedEntry]) throws -> ExchangedCredentialBatch {
        if #available(iOS 26.4, macOS 26.4, *) {
            let batch = CredentialExchange.batch(from: CredentialExchange.exportedData(entries, formatVersion: .v1))
            XCTAssertEqual(batch.otherCredentialCount, 0)
            return batch
        }
        return batch(entries.compactMap(\.passkey), items: entries.map(\.item))
    }

    private func makeEntries(drafts: [EntryDraftPayload]) throws -> [KPEntry] {
        let root = KPGroup(name: "Root")
        return try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey)
            .creatingEntries(drafts, inGroup: root.id)
            .rootGroup.entries
    }

    /// The entries as a later session reads them from the saved file.
    private func writtenAndRead(_ drafts: [EntryDraftPayload]) throws -> [KPEntry] {
        let root = KPGroup(name: "Root")
        let draft = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey)
            .creatingEntries(drafts, inGroup: root.id)
        let compositeKey = KDBXCrypto.compositeKey(password: "credential-export-test")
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
        let entries = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: compositeKey, sessionKey: sessionKey)
            .rootGroup.entries
        XCTAssertEqual(entries.map(\.title), drafts.map(\.title))
        return entries
    }
}
