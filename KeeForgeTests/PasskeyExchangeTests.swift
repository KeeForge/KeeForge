import CryptoKit
import XCTest
@testable import KeeForge

final class PasskeyExchangeTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)

    // MARK: - Import preview

    func testPreviewMapsAPasskeyToTheFieldsAutoFillRegistrationWrites() throws {
        let key = P256.Signing.PrivateKey()
        let passkey = makePasskey(key: key)

        let preview = PasskeyImport.preview(of: batch([passkey]), existing: [])

        XCTAssertTrue(preview.skippedPasskeys.isEmpty)
        let item = try XCTUnwrap(preview.items.first)
        XCTAssertEqual(item.title, "Example")
        XCTAssertEqual(item.relyingPartyID, "example.com")
        XCTAssertEqual(item.userName, "alice@example.com")
        let draft = item.draft
        XCTAssertEqual(draft.title, "Example")
        XCTAssertEqual(draft.username, "alice@example.com")
        XCTAssertEqual(draft.url, "https://example.com")
        XCTAssertEqual(draft.password, "")
        XCTAssertEqual(draft.customFields[PasskeyCredential.credentialIDKey], base64URLEncode(passkey.credentialID))
        XCTAssertEqual(draft.customFields[PasskeyCredential.userHandleKey], base64URLEncode(passkey.userHandle))
        XCTAssertEqual(draft.customFields[PasskeyCredential.relyingPartyKey], "example.com")
        XCTAssertEqual(draft.customFields[PasskeyCredential.usernameKey], "alice@example.com")
        XCTAssertEqual(draft.customFields[PasskeyCredential.privateKeyPEMKey], key.pemRepresentation)
        XCTAssertEqual(draft.protectedCustomFieldKeys, [
            PasskeyCredential.credentialIDKey, PasskeyCredential.privateKeyPEMKey, PasskeyCredential.userHandleKey,
        ])
    }

    func testPreviewFallsBackToTheRelyingPartyAndDisplayNameForBlankValues() throws {
        var passkey = makePasskey()
        passkey.itemTitle = "  "
        passkey.userName = ""
        passkey.userDisplayName = "Alice"

        let item = try XCTUnwrap(PasskeyImport.preview(of: batch([passkey]), existing: []).items.first)

        XCTAssertEqual(item.title, "example.com")
        XCTAssertEqual(item.draft.username, "Alice")
        XCTAssertEqual(item.draft.customFields[PasskeyCredential.usernameKey], "Alice")
    }

    func testPreviewSkipsPasskeysAlreadyInTheDatabaseOrRepeatedInTheExport() {
        let stored = makePasskey()
        var sameIdentityOtherCase = makePasskey()
        sameIdentityOtherCase.relyingPartyID = "Example.COM"
        sameIdentityOtherCase.credentialID = stored.credentialID
        let fresh = makePasskey()
        var repeated = makePasskey()
        repeated.credentialID = fresh.credentialID
        repeated.itemTitle = "Repeated"
        let existing: Set<PasskeyImport.Identity> = [
            PasskeyImport.Identity(relyingPartyID: stored.relyingPartyID, credentialID: stored.credentialID),
        ]

        let preview = PasskeyImport.preview(of: batch([sameIdentityOtherCase, fresh, repeated]), existing: existing)

        XCTAssertEqual(preview.items.map(\.draft.customFields[PasskeyCredential.credentialIDKey]),
                       [base64URLEncode(fresh.credentialID)])
        XCTAssertEqual(preview.skippedPasskeys.map(\.reason), [.alreadyInDatabase, .duplicateInExport])
        XCTAssertEqual(preview.skippedPasskeys.map(\.title), ["Example", "Repeated"])
    }

    func testPreviewSkipsKeysThatAreNotP256() {
        var p384 = makePasskey()
        p384.privateKey = P384.Signing.PrivateKey().derRepresentation
        var raw = makePasskey()
        raw.privateKey = P256.Signing.PrivateKey().rawRepresentation
        var garbage = makePasskey()
        garbage.privateKey = Data(repeating: 0x30, count: 40)
        var empty = makePasskey()
        empty.privateKey = Data()

        let preview = PasskeyImport.preview(of: batch([p384, raw, garbage, empty]), existing: [])

        XCTAssertTrue(preview.items.isEmpty)
        XCTAssertEqual(preview.skippedPasskeys.map(\.reason), Array(repeating: .unsupportedKey, count: 4))
    }

    func testPreviewSkipsPasskeysThatCarryExtensionState() {
        var withExtensionState = makePasskey()
        withExtensionState.carriesExtensionState = true
        let plain = makePasskey()

        let preview = PasskeyImport.preview(of: batch([withExtensionState, plain]), existing: [])

        XCTAssertEqual(preview.items.map(\.draft.customFields[PasskeyCredential.credentialIDKey]),
                       [base64URLEncode(plain.credentialID)])
        XCTAssertEqual(preview.skippedPasskeys.map(\.reason), [.extensionState])
        XCTAssertEqual(preview.skippedPasskeys.map(\.relyingPartyID), ["example.com"])
    }

    func testPreviewSkipsIncompletePasskeys() {
        var noCredentialID = makePasskey()
        noCredentialID.credentialID = Data()
        var longCredentialID = makePasskey()
        longCredentialID.credentialID = Data(repeating: 1, count: 1_024)
        var noUserHandle = makePasskey()
        noUserHandle.userHandle = Data()
        var longUserHandle = makePasskey()
        longUserHandle.userHandle = Data(repeating: 1, count: 65)
        var noUser = makePasskey()
        noUser.userName = " "
        noUser.userDisplayName = ""
        var badRelyingParty = makePasskey()
        badRelyingParty.relyingPartyID = "user@example.com"

        let preview = PasskeyImport.preview(
            of: batch([noCredentialID, longCredentialID, noUserHandle, longUserHandle, noUser, badRelyingParty]),
            existing: []
        )

        XCTAssertTrue(preview.items.isEmpty)
        XCTAssertEqual(preview.skippedPasskeys.map(\.reason), Array(repeating: .invalidData, count: 6))
    }

    func testPreviewAcceptsTheLongestValuesWebAuthnAllows() {
        var passkey = makePasskey()
        passkey.credentialID = Data(repeating: 7, count: 1_023)
        passkey.userHandle = Data(repeating: 9, count: 64)

        XCTAssertEqual(PasskeyImport.preview(of: batch([passkey]), existing: []).items.count, 1)
    }

    func testPreviewSkipsFieldReferencesInAnyText() {
        let reference = "{REF:P@I:46C9B1FFBD4ABC4BBB260C6190BAD20C}"
        var inTitle = makePasskey()
        inTitle.itemTitle = reference
        var inUserName = makePasskey()
        inUserName.userName = "x" + reference
        var inDisplayName = makePasskey()
        inDisplayName.userDisplayName = reference

        let preview = PasskeyImport.preview(of: batch([inTitle, inUserName, inDisplayName]), existing: [])

        XCTAssertTrue(preview.items.isEmpty)
        XCTAssertEqual(preview.skippedPasskeys.map(\.reason), Array(repeating: .fieldReference, count: 3))
    }

    func testPreviewBoundsTheSourceName() {
        let longName = String(repeating: "N", count: PasskeyImport.maximumSourceNameLength + 20)
        let preview = PasskeyImport.preview(
            of: ExchangedCredentialBatch(sourceName: longName, passkeys: [], items: [], otherCredentialCount: 4),
            existing: []
        )

        XCTAssertEqual(preview.sourceName.count, PasskeyImport.maximumSourceNameLength)
        XCTAssertTrue(preview.items.isEmpty)
    }

    func testRelyingPartyIDsMustBePlainDomains() {
        for valid in ["example.com", "login.example.co.uk", "a-b.example.org"] {
            XCTAssertTrue(PasskeyImport.isValidRelyingPartyID(valid), valid)
        }
        let tooLong = String(repeating: "a.", count: 127) + "com"
        for invalid in ["", " example.com", "example.com/", "https://example.com", "user@example.com",
                        "example.com:443", ".example.com", "example.com.", "example..com", "exa mple.com",
                        "exämple.com", "example.com?x", tooLong] {
            XCTAssertFalse(PasskeyImport.isValidRelyingPartyID(invalid), invalid)
        }
    }

    // MARK: - Export and round trip

    func testExportPayloadReencodesEachStoredKeyAsPKCS8() throws {
        let key = P256.Signing.PrivateKey()
        let imported = makePasskey(key: key)
        let entries = try makeEntries(from: [imported])

        let exported = try XCTUnwrap(PasskeyExport.passkey(from: try XCTUnwrap(entries.first), sessionKey: sessionKey))

        XCTAssertEqual(exported.privateKey, key.derRepresentation)
        XCTAssertEqual(exported.credentialID, imported.credentialID)
        XCTAssertEqual(exported.userHandle, imported.userHandle)
        XCTAssertEqual(exported.relyingPartyID, "example.com")
        XCTAssertEqual(exported.userName, "alice@example.com")
        XCTAssertEqual(exported.userDisplayName, "alice@example.com")
        XCTAssertEqual(exported.itemTitle, "Example")
    }

    func testAPasskeyExportCountsEntriesWhoseKeyCannotBeReadAndSkipsEntriesWithout() throws {
        let readable = try makeEntries(from: [makePasskey()])
        let otherSession = try makeEntries(from: [makePasskey()], sessionKey: SymmetricKey(size: .bits256))
        var badPEM = try XCTUnwrap(makeEntries(from: [makePasskey()]).first)
        badPEM.passkeyPrivateKey = try EncryptedValue.encrypt("-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----",
                                                              using: sessionKey)
        let plain = KPEntry(title: "Login", username: "bob", password: try EncryptedValue.encrypt("pw", using: sessionKey))

        let payload = CredentialExport.payload(from: readable + otherSession + [badPEM, plain], scope: .passkeys,
                                               sessionKey: sessionKey)

        XCTAssertEqual(payload.entries.compactMap(\.passkey).count, 1)
        XCTAssertEqual(payload.entries.map(\.item), [ExchangedItem(title: "Example")], "the passkey and its title only")
        XCTAssertEqual(payload.unreadableCount, 2)
        XCTAssertEqual(payload.emptyCount, 1)
    }

    func testExportedPasskeysImportIntoEntriesThatSignWithTheSameKey() throws {
        let key = P256.Signing.PrivateKey()
        let original = try makeEntries(from: [makePasskey(key: key)])
        let exported = CredentialExport.payload(from: original, scope: .everything, sessionKey: sessionKey)
            .entries.compactMap(\.passkey)

        let preview = PasskeyImport.preview(of: batch(exported), existing: [])
        let imported = try makeEntries(drafts: preview.items.map(\.draft))

        let credential = try XCTUnwrap(imported.first?.passkeyCredential)
        let originalCredential = try XCTUnwrap(original.first?.passkeyCredential)
        XCTAssertEqual(credential.relyingParty, originalCredential.relyingParty)
        XCTAssertEqual(credential.credentialIDData, originalCredential.credentialIDData)
        XCTAssertEqual(credential.userHandleData, originalCredential.userHandleData)
        XCTAssertEqual(credential.username, originalCredential.username)
        let storedKey = try PasskeyCrypto.privateKey(fromPEM: try credential.privateKeyPEM(using: sessionKey))
        XCTAssertEqual(storedKey.rawRepresentation, key.rawRepresentation)
        let message = Data("challenge".utf8)
        XCTAssertTrue(key.publicKey.isValidSignature(try storedKey.signature(for: message), for: message))
    }

    func testImportingAnExportOfTheSameDatabaseSkipsEveryPasskey() throws {
        let entries = try makeEntries(from: [makePasskey(), makePasskey()])
        let exported = CredentialExport.payload(from: entries, scope: .passkeys, sessionKey: sessionKey)
            .entries.compactMap(\.passkey)

        let preview = PasskeyImport.preview(of: batch(exported), existing: PasskeyImport.identities(of: entries))

        XCTAssertTrue(preview.items.isEmpty)
        XCTAssertEqual(preview.skippedPasskeys.map(\.reason), [.alreadyInDatabase, .alreadyInDatabase])
    }

    // MARK: - Helpers

    private func makePasskey(key: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) -> ExchangedPasskey {
        ExchangedPasskey(
            itemTitle: "Example",
            relyingPartyID: "example.com",
            userName: "alice@example.com",
            userDisplayName: "Alice",
            credentialID: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
            userHandle: Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            privateKey: key.derRepresentation
        )
    }

    private func batch(_ passkeys: [ExchangedPasskey]) -> ExchangedCredentialBatch {
        ExchangedCredentialBatch(sourceName: "Other App", passkeys: passkeys, items: [], otherCredentialCount: 0)
    }

    private func makeEntries(from passkeys: [ExchangedPasskey], sessionKey: SymmetricKey? = nil) throws -> [KPEntry] {
        let preview = PasskeyImport.preview(of: batch(passkeys), existing: [])
        XCTAssertEqual(preview.items.count, passkeys.count)
        return try makeEntries(drafts: preview.items.map(\.draft), sessionKey: sessionKey)
    }

    /// The entries the import's save path builds: `DatabaseDraft.creatingEntries`.
    private func makeEntries(drafts: [EntryDraftPayload], sessionKey: SymmetricKey? = nil) throws -> [KPEntry] {
        let root = KPGroup(name: "Root")
        let draft = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey ?? self.sessionKey)
            .creatingEntries(drafts, inGroup: root.id)
        return draft.rootGroup.entries
    }
}
