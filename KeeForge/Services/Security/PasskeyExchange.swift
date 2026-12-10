import CryptoKit
import Foundation
import SiteMatching

/// One passkey as the FIDO Credential Exchange Format carries it, without the
/// system's exchange types, so the mapping below runs and tests on every OS.
/// `privateKey` is the PKCS#8 DER key: keep a value only while the import
/// screen is open or the export is being handed over.
struct ExchangedPasskey: Sendable, Equatable {
    var itemTitle: String
    var relyingPartyID: String
    var userName: String
    var userDisplayName: String
    var credentialID: Data
    var userHandle: Data
    var privateKey: Data
    /// The exporter sent FIDO2 extension state, such as a PRF secret or a large
    /// blob, which KeeForge can neither store nor answer with.
    var carriesExtensionState = false
}

/// What another app handed over: its passkeys, and how many credentials of
/// other kinds it sent along, which KeeForge does not import.
struct ExchangedPasskeyBatch: Sendable {
    let sourceName: String
    let passkeys: [ExchangedPasskey]
    let otherCredentialCount: Int
}

/// Passkeys received from another app, read into entries before anything
/// touches the database. Holds private keys in plaintext: keep it only as long
/// as the import screen is open.
struct PasskeyImportPreview: Sendable {
    struct Item: Sendable, Equatable {
        let title: String
        let relyingPartyID: String
        let userName: String
        let draft: EntryDraftPayload
    }

    struct SkippedPasskey: Sendable, Equatable {
        let title: String
        let relyingPartyID: String
        let reason: SkipReason
    }

    enum SkipReason: Sendable, Equatable {
        /// The database already holds a passkey with this relying party and credential ID.
        case alreadyInDatabase
        /// An earlier passkey of the same export has this relying party and credential ID.
        case duplicateInExport
        /// KeeForge signs only with ES256 (P-256) keys.
        case unsupportedKey
        /// Without its extension state the passkey would still sign in, but a
        /// relying party's PRF or large blob data would be lost.
        case extensionState
        case invalidData
        /// Fills resolve `{REF:…}` against the whole database, so values from
        /// another app never carry one.
        case fieldReference
    }

    let sourceName: String
    let items: [Item]
    let skippedPasskeys: [SkippedPasskey]
    let otherCredentialCount: Int
}

enum PasskeyImport {
    /// The identity two passkeys share when one would replace the other at sign-in.
    struct Identity: Hashable, Sendable {
        let relyingParty: String
        let credentialID: Data

        init(relyingPartyID: String, credentialID: Data) {
            relyingParty = SiteHost.relyingPartyKey(relyingPartyID)
            self.credentialID = credentialID
        }
    }

    /// WebAuthn caps credential IDs at 1023 bytes and user handles at 64.
    static let maximumCredentialIDLength = 1023
    static let maximumUserHandleLength = 64
    static let maximumRelyingPartyIDLength = 253
    /// Bounds a display string another app supplies.
    static let maximumSourceNameLength = 64

    private static let relyingPartyIDCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-"
    )

    static func identities(of entries: [KPEntry]) -> Set<Identity> {
        Set(entries.compactMap { entry in
            guard let passkey = entry.passkeyCredential, let credentialID = passkey.credentialIDData else { return nil }
            return Identity(relyingPartyID: passkey.relyingParty, credentialID: credentialID)
        })
    }

    static func preview(of batch: ExchangedPasskeyBatch, existing: Set<Identity>) -> PasskeyImportPreview {
        var seen = existing
        var items: [PasskeyImportPreview.Item] = []
        var skipped: [PasskeyImportPreview.SkippedPasskey] = []

        for passkey in batch.passkeys {
            let title = displayTitle(of: passkey)
            func skip(_ reason: PasskeyImportPreview.SkipReason) {
                skipped.append(.init(title: title, relyingPartyID: passkey.relyingPartyID, reason: reason))
            }

            let texts = [passkey.itemTitle, passkey.relyingPartyID, passkey.userName, passkey.userDisplayName]
            if texts.contains(where: FieldReferenceResolver.containsReference) {
                skip(.fieldReference)
                continue
            }
            guard let userName = userName(of: passkey), isValid(passkey) else {
                skip(.invalidData)
                continue
            }
            if passkey.carriesExtensionState {
                skip(.extensionState)
                continue
            }
            guard let privateKey = try? P256.Signing.PrivateKey(derRepresentation: passkey.privateKey) else {
                skip(.unsupportedKey)
                continue
            }
            let identity = Identity(relyingPartyID: passkey.relyingPartyID, credentialID: passkey.credentialID)
            guard seen.insert(identity).inserted else {
                skip(existing.contains(identity) ? .alreadyInDatabase : .duplicateInExport)
                continue
            }

            items.append(.init(
                title: title,
                relyingPartyID: passkey.relyingPartyID,
                userName: userName,
                draft: draft(for: passkey, title: title, userName: userName, privateKeyPEM: privateKey.pemRepresentation)
            ))
        }

        return PasskeyImportPreview(
            sourceName: String(batch.sourceName.prefix(maximumSourceNameLength)),
            items: items,
            skippedPasskeys: skipped,
            otherCredentialCount: batch.otherCredentialCount
        )
    }

    /// The same fields and protection AutoFill passkey registration writes.
    private static func draft(
        for passkey: ExchangedPasskey,
        title: String,
        userName: String,
        privateKeyPEM: String
    ) -> EntryDraftPayload {
        EntryDraftPayload(
            title: title,
            username: userName,
            url: "https://\(passkey.relyingPartyID)",
            customFields: [
                PasskeyCredential.credentialIDKey: base64URLEncode(passkey.credentialID),
                PasskeyCredential.privateKeyPEMKey: privateKeyPEM,
                PasskeyCredential.relyingPartyKey: passkey.relyingPartyID,
                PasskeyCredential.usernameKey: userName,
                PasskeyCredential.userHandleKey: base64URLEncode(passkey.userHandle),
            ],
            protectedCustomFieldKeys: [
                PasskeyCredential.credentialIDKey,
                PasskeyCredential.privateKeyPEMKey,
                PasskeyCredential.userHandleKey,
            ]
        )
    }

    private static func displayTitle(of passkey: ExchangedPasskey) -> String {
        let title = passkey.itemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? passkey.relyingPartyID : title
    }

    /// KeePassXC requires a user name on every passkey; a blank one falls back
    /// to the display name the relying party gave.
    private static func userName(of passkey: ExchangedPasskey) -> String? {
        for candidate in [passkey.userName, passkey.userDisplayName]
        where candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return candidate
        }
        return nil
    }

    private static func isValid(_ passkey: ExchangedPasskey) -> Bool {
        (1...maximumCredentialIDLength).contains(passkey.credentialID.count)
            && (1...maximumUserHandleLength).contains(passkey.userHandle.count)
            && isValidRelyingPartyID(passkey.relyingPartyID)
    }

    /// A relying party ID is a domain: only host characters, nothing a URL
    /// could read as a user, port, or path, and a host `SiteHost` accepts.
    static func isValidRelyingPartyID(_ value: String) -> Bool {
        guard (1...maximumRelyingPartyIDLength).contains(value.utf8.count),
              value.unicodeScalars.allSatisfy(relyingPartyIDCharacters.contains),
              value.hasPrefix(".") == false, value.hasSuffix(".") == false, value.contains("..") == false
        else { return false }
        return SiteHost(value) != nil
    }
}

enum PasskeyExport {
    struct Payload: Sendable {
        let passkeys: [ExchangedPasskey]
        /// Passkey entries whose stored fields or key could not be read.
        let unreadableCount: Int
    }

    /// Decrypts each entry's private key only to re-encode it as PKCS#8 DER,
    /// the form the exchange format carries. Run off the main actor.
    static func payload(from entries: [KPEntry], sessionKey: SymmetricKey) -> Payload {
        var passkeys: [ExchangedPasskey] = []
        var unreadableCount = 0
        for entry in entries {
            guard let passkey = entry.passkeyCredential,
                  let credentialID = passkey.credentialIDData, credentialID.isEmpty == false,
                  let userHandle = passkey.userHandleData, userHandle.isEmpty == false,
                  let pem = try? passkey.privateKeyPEM(using: sessionKey),
                  let privateKey = try? PasskeyCrypto.privateKey(fromPEM: pem)
            else {
                unreadableCount += 1
                continue
            }
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            passkeys.append(ExchangedPasskey(
                itemTitle: title.isEmpty ? passkey.relyingParty : title,
                relyingPartyID: passkey.relyingParty,
                userName: passkey.username,
                userDisplayName: passkey.username,
                credentialID: credentialID,
                userHandle: userHandle,
                privateKey: privateKey.derRepresentation
            ))
        }
        return Payload(passkeys: passkeys, unreadableCount: unreadableCount)
    }
}
