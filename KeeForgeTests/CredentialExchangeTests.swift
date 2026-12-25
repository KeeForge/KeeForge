import AuthenticationServices
import CryptoKit
import XCTest
@testable import KeeForge

final class CredentialExchangeTests: XCTestCase {
    func testImportTokenComesOnlyFromTheCredentialExchangeActivity() throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { throw XCTSkip("Credential exchange needs iOS 26 or macOS 26") }
        let token = UUID()
        let activity = NSUserActivity(activityType: ASCredentialExchangeActivity)
        activity.userInfo = [ASCredentialImportToken: token]
        XCTAssertEqual(CredentialExchange.importToken(from: activity), token)

        let wrongValue = NSUserActivity(activityType: ASCredentialExchangeActivity)
        wrongValue.userInfo = [ASCredentialImportToken: token.uuidString]
        XCTAssertNil(CredentialExchange.importToken(from: wrongValue))

        let otherActivity = NSUserActivity(activityType: "com.example.other")
        otherActivity.userInfo = [ASCredentialImportToken: token]
        XCTAssertNil(CredentialExchange.importToken(from: otherActivity))
    }

    func testBatchReadsPasskeysAndLoginsFromEveryAccount() throws {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw XCTSkip("Reading an export needs iOS 26.4 or macOS 26.4") }
        let key = P256.Signing.PrivateKey()
        let passkey = ASImportableCredential.Passkey(
            credentialID: Data([1, 2, 3]), relyingPartyIdentifier: "example.com", userName: "alice",
            userDisplayName: "Alice", userHandle: Data([4, 5]), key: key.derRepresentation
        )
        let login = ASImportableCredential.BasicAuthentication(
            userName: ASImportableEditableField(id: nil, fieldType: .string, value: "bob"),
            password: ASImportableEditableField(id: nil, fieldType: .concealedString, value: "secret")
        )
        let now = Date()
        let first = ASImportableAccount(id: Data([9]), userName: "", email: "", collections: [], items: [
            ASImportableItem(id: Data([1]), created: now, lastModified: now, title: "Example",
                             credentials: [.passkey(passkey), .basicAuthentication(login)]),
        ])
        let second = ASImportableAccount(id: Data([8]), userName: "", email: "", collections: [], items: [
            ASImportableItem(id: Data([2]), created: now, lastModified: now, title: "Second",
                             credentials: [.passkey(passkey)]),
            ASImportableItem(id: Data([3]), created: now, lastModified: now, title: "Login",
                             credentials: [.basicAuthentication(login)]),
        ])
        let data = ASExportedCredentialData(accounts: [first, second], formatVersion: .v1,
                                            exporterRelyingPartyIdentifier: "other.example",
                                            exporterDisplayName: "Other App", timestamp: now)

        let batch = CredentialExchange.batch(from: data)

        XCTAssertEqual(batch.sourceName, "Other App")
        XCTAssertEqual(batch.otherCredentialCount, 0)
        XCTAssertEqual(batch.passkeys.map(\.itemTitle), ["Example", "Second"])
        XCTAssertEqual(batch.items, [
            ExchangedItem(title: "Example", logins: [.init(userName: "bob", password: "secret")]),
            ExchangedItem(title: "Login", logins: [.init(userName: "bob", password: "secret")]),
        ])
        XCTAssertEqual(batch.passkeys.first, ExchangedPasskey(
            itemTitle: "Example", relyingPartyID: "example.com", userName: "alice", userDisplayName: "Alice",
            credentialID: Data([1, 2, 3]), userHandle: Data([4, 5]), privateKey: key.derRepresentation
        ))
    }

    func testBatchReadsEachSupportedCredentialOfAnItemAndCountsTheRest() throws {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw XCTSkip("Reading an export needs iOS 26.4 or macOS 26.4") }
        func field(_ value: String, _ type: ASImportableEditableField.FieldType = .string, label: String? = nil) -> ASImportableEditableField {
            ASImportableEditableField(id: nil, fieldType: type, value: value, label: label)
        }
        let secret = Data("12345678901234567890".utf8)
        let credentials: [ASImportableCredential] = [
            .basicAuthentication(.init(userName: field("ada"), password: field("pw", .concealedString))),
            .totp(.init(secret: secret, period: 30, digits: 6, userName: "ada", algorithm: .sha512, issuer: "Example")),
            .note(.init(content: field("A note"))),
            .creditCard(.init(number: field("4111111111111111", .concealedString), fullName: field("Ada Example"),
                              cardType: field("Visa"), verificationNumber: field("123", .concealedString),
                              pin: field("9876", .concealedString), expiryDate: field("2030-04", .yearMonth),
                              validFrom: nil)),
            .customFields(.init(id: nil, label: "Extra", fields: [
                field("abc", .concealedString, label: "Recovery Code"), field("42", .number, label: "Account"),
            ])),
            .wifi(.init(ssid: field("Home"), networkSecurityType: field("wpa2-personal", .wifiNetworkSecurityType),
                        passphrase: field("wifi-pass", .concealedString), hidden: field("TRUE", .boolean))),
            .sshKey(.init(keyType: "ssh-ed25519", privateKey: Data([1, 2, 3]), keyComment: "laptop", creationDate: nil,
                         expiryDate: nil, keyGenerationSource: nil)),
            .address(.init(streetAddress: field("1 Main St"), postalCode: nil, city: nil, territory: nil, country: nil,
                           telephone: nil)),
        ]
        let item = ASImportableItem(
            id: Data([1]), title: "Everything",
            scope: ASImportableCredentialScope(urls: [try XCTUnwrap(URL(string: "https://example.com/login"))]),
            credentials: credentials, tags: ["Work"]
        )
        let wifiOnly = ASImportableItem(id: Data([2]), title: "Wi-Fi", credentials: [
            .wifi(.init(ssid: field("Office"), networkSecurityType: nil, passphrase: nil)),
        ])
        let data = ASExportedCredentialData(
            accounts: [ASImportableAccount(id: Data([9]), userName: "", email: "", collections: [], items: [item, wifiOnly])],
            formatVersion: .v1, exporterRelyingPartyIdentifier: "other.example", exporterDisplayName: "Other App",
            timestamp: Date()
        )

        let batch = CredentialExchange.batch(from: data)

        XCTAssertEqual(batch.otherCredentialCount, 1, "only the address")
        XCTAssertTrue(batch.passkeys.isEmpty)
        XCTAssertEqual(batch.items, [ExchangedItem(
            title: "Everything",
            urls: ["https://example.com/login"],
            tags: ["Work"],
            logins: [.init(userName: "ada", password: "pw")],
            codes: [.init(secret: secret, period: 30, digits: 6, algorithm: .sha512, userName: "ada", issuer: "Example")],
            notes: ["A note"],
            cards: [.init(number: "4111111111111111", holderName: "Ada Example", expiry: "2030-04",
                          verificationNumber: "123", pin: "9876", cardType: "Visa")],
            fields: [
                .init(label: "Recovery Code", value: "abc", isConcealed: true),
                .init(label: "Account", value: "42", isConcealed: false),
            ],
            wifiNetworks: [.init(ssid: "Home", securityType: "wpa2-personal", passphrase: "wifi-pass", isHidden: true)],
            sshKeys: [.init(privateKey: Data([1, 2, 3]), comment: "laptop")]
        ), ExchangedItem(title: "Wi-Fi", wifiNetworks: [.init(ssid: "Office")])])
    }

    func testBatchMarksPasskeysThatCarryExtensionState() throws {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw XCTSkip("Reading an export needs iOS 26.4 or macOS 26.4") }
        func passkey(_ extensions: ASImportableFIDO2Extensions?) -> ASImportableCredential {
            .passkey(ASImportableCredential.Passkey(
                credentialID: Data([1]), relyingPartyIdentifier: "example.com", userName: "alice",
                userDisplayName: "Alice", userHandle: Data([2]), key: P256.Signing.PrivateKey().derRepresentation,
                fido2Extensions: extensions
            ))
        }
        let hmac = ASImportableFIDO2HMACCredential(algorithm: .sha256, credentialWithUV: Data(repeating: 1, count: 32),
                                                   credentialWithoutUV: Data(repeating: 2, count: 32))
        let largeBlob = ASImportableFIDO2LargeBlob(uncompressedSize: 3, data: Data([4, 5, 6]))
        let now = Date()
        let account = ASImportableAccount(id: Data([9]), userName: "", email: "", collections: [], items: [
            ASImportableItem(id: Data([1]), created: now, lastModified: now, title: "PRF",
                             credentials: [passkey(ASImportableFIDO2Extensions(hmacCredentials: hmac))]),
            ASImportableItem(id: Data([2]), created: now, lastModified: now, title: "Large blob",
                             credentials: [passkey(ASImportableFIDO2Extensions(largeBlob: largeBlob))]),
            ASImportableItem(id: Data([3]), created: now, lastModified: now, title: "Empty",
                             credentials: [passkey(ASImportableFIDO2Extensions())]),
            ASImportableItem(id: Data([4]), created: now, lastModified: now, title: "None",
                             credentials: [passkey(nil)]),
        ])
        let data = ASExportedCredentialData(accounts: [account], formatVersion: .v1,
                                            exporterRelyingPartyIdentifier: "other.example",
                                            exporterDisplayName: "Other App", timestamp: now)

        let batch = CredentialExchange.batch(from: data)

        XCTAssertEqual(batch.passkeys.map(\.carriesExtensionState), [true, true, false, false])
    }

    func testExportedDataCarriesEachEntryWithRandomIdentifiersAndTheExportDate() throws {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw XCTSkip("Reading an export needs iOS 26.4 or macOS 26.4") }
        let first = ExchangedPasskey(itemTitle: "One", relyingPartyID: "one.example", userName: "a", userDisplayName: "A",
                                     credentialID: Data([1]), userHandle: Data([2]), privateKey: Data([3]))
        let second = ExchangedPasskey(itemTitle: "Two", relyingPartyID: "two.example", userName: "b", userDisplayName: "B",
                                      credentialID: Data([4]), userHandle: Data([5]), privateKey: Data([6]))
        let entries = [first, second].map { ExportedEntry(item: ExchangedItem(title: $0.itemTitle), passkey: $0) }
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)

        let data = CredentialExchange.exportedData(entries, formatVersion: .v1, timestamp: timestamp)
        let again = CredentialExchange.exportedData(entries, formatVersion: .v1, timestamp: timestamp)

        XCTAssertEqual(data.formatVersion, .v1)
        XCTAssertEqual(data.exporterRelyingPartyIdentifier, CredentialExchange.exporterRelyingPartyIdentifier)
        XCTAssertEqual(data.exporterDisplayName, CredentialExchange.exporterDisplayName)
        XCTAssertEqual(data.timestamp, timestamp)
        let account = try XCTUnwrap(data.accounts.first)
        XCTAssertEqual(data.accounts.count, 1)
        XCTAssertEqual(account.userName, "")
        XCTAssertEqual(account.email, "")
        XCTAssertEqual(account.items.map(\.title), ["One", "Two"])
        XCTAssertTrue(account.items.allSatisfy { $0.created == timestamp && $0.lastModified == timestamp })
        XCTAssertTrue(account.items.allSatisfy { $0.scope == nil && $0.tags.isEmpty })
        XCTAssertEqual(Set(account.items.map(\.id)).count, 2)
        XCTAssertNotEqual(account.id, again.accounts.first?.id)
        XCTAssertNotEqual(account.items.map(\.id), again.accounts.first?.items.map(\.id))
        XCTAssertEqual(CredentialExchange.batch(from: data).passkeys, [first, second])
        XCTAssertTrue(CredentialExchange.batch(from: data).items.isEmpty)
    }

    func testExportedDataCarriesEveryCredentialOfAnEntryAndReadsBackUnchanged() throws {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw XCTSkip("Reading an export needs iOS 26.4 or macOS 26.4") }
        let passkey = ExchangedPasskey(itemTitle: "Everything", relyingPartyID: "example.com", userName: "ada",
                                       userDisplayName: "ada", credentialID: Data([1]), userHandle: Data([2]),
                                       privateKey: P256.Signing.PrivateKey().derRepresentation)
        let item = ExchangedItem(
            title: "Everything",
            urls: ["https://example.com/login", "https://example.org"],
            tags: ["Work", "Mail"],
            logins: [.init(userName: "ada", password: "pw")],
            codes: [.init(secret: Data("12345678901234567890".utf8), period: 60, digits: 8, algorithm: .sha256,
                          userName: "ada", issuer: "Example")],
            notes: ["A note"],
            cards: [.init(number: "4111111111111111", holderName: "Ada Example", expiry: "2030-04",
                          verificationNumber: "123", pin: "9876", cardType: "Visa", validFrom: "04/26")],
            fields: [
                .init(label: "Recovery Code", value: "abc", isConcealed: true),
                .init(label: "Account", value: "42", isConcealed: false),
            ],
            wifiNetworks: [.init(ssid: "Home", securityType: "wpa3-personal", passphrase: "wifi-pass", isHidden: true)]
        )

        let data = CredentialExchange.exportedData([ExportedEntry(item: item, passkey: passkey)], formatVersion: .v1)

        let exported = try XCTUnwrap(data.accounts.first?.items.first)
        XCTAssertEqual(exported.scope?.urls.map(\.absoluteString), item.urls)
        XCTAssertEqual(exported.tags, item.tags)
        var types: [String: ASImportableEditableField.FieldType] = [:]
        for credential in exported.credentials {
            switch credential {
            case .basicAuthentication(let login):
                types["user name"] = login.userName?.fieldType
                types["password"] = login.password?.fieldType
            case .creditCard(let card):
                types["number"] = card.number?.fieldType
                types["CVV"] = card.verificationNumber?.fieldType
                types["PIN"] = card.pin?.fieldType
                types["expiry"] = card.expiryDate?.fieldType
                types["valid from"] = card.validFrom?.fieldType
            case .customFields(let custom):
                for field in custom.fields {
                    types[field.label ?? ""] = field.fieldType
                }
            case .wifi(let network):
                types["SSID"] = network.ssid?.fieldType
                types["security"] = network.networkSecurityType?.fieldType
                types["passphrase"] = network.passphrase?.fieldType
                types["hidden"] = network.hidden?.fieldType
            default:
                break
            }
        }
        XCTAssertEqual(types, [
            "user name": .string, "password": .concealedString, "number": .concealedString, "CVV": .concealedString,
            "PIN": .concealedString, "expiry": .yearMonth, "valid from": .string,
            "Recovery Code": .concealedString, "Account": .string,
            "SSID": .string, "security": .wifiNetworkSecurityType, "passphrase": .concealedString, "hidden": .boolean,
        ])
        let batch = CredentialExchange.batch(from: data)
        XCTAssertEqual(batch.otherCredentialCount, 0)
        XCTAssertEqual(batch.passkeys, [passkey])
        XCTAssertEqual(batch.items, [item])
    }

    func testExportedDataNeverCarriesAnSSHKeyAndKeepsAnUnknownSecurityTypeAsText() throws {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw XCTSkip("Reading an export needs iOS 26.4 or macOS 26.4") }
        let item = ExchangedItem(
            title: "Network",
            wifiNetworks: [.init(ssid: "Lab", securityType: "WPA2 Enterprise", passphrase: "")],
            sshKeys: [.init(privateKey: SSHKeyImportTestKeys.ed25519.pkcs8, comment: "laptop")]
        )

        let data = CredentialExchange.exportedData([ExportedEntry(item: item)], formatVersion: .v1)

        let credentials = try XCTUnwrap(data.accounts.first?.items.first?.credentials)
        XCTAssertEqual(credentials.count, 1)
        guard case .wifi(let network) = try XCTUnwrap(credentials.first) else { return XCTFail("only the network") }
        XCTAssertEqual(network.networkSecurityType?.fieldType, .string)
        XCTAssertEqual(network.networkSecurityType?.value, "WPA2 Enterprise")
        XCTAssertNil(network.passphrase)
        XCTAssertNil(network.hidden)
    }

    func testExportedDataLeavesEmptyValuesOut() throws {
        guard #available(iOS 26.4, macOS 26.4, *) else { throw XCTSkip("Reading an export needs iOS 26.4 or macOS 26.4") }
        let item = ExchangedItem(title: "Website only", urls: ["https://example.com"], logins: [.init()],
                                 cards: [.init(number: "4111111111111111")], fields: [.init(label: "Blank", value: "", isConcealed: false)])

        let exported = try XCTUnwrap(CredentialExchange.exportedData([ExportedEntry(item: item)], formatVersion: .v1)
            .accounts.first?.items.first)

        XCTAssertEqual(exported.credentials, [
            .basicAuthentication(.init()),
            .creditCard(.init(number: ASImportableEditableField(id: nil, fieldType: .concealedString, value: "4111111111111111"),
                              fullName: nil, cardType: nil, verificationNumber: nil, pin: nil, expiryDate: nil, validFrom: nil)),
        ])
    }
}
