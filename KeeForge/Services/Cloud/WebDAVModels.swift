import CryptoKit
import Foundation
import RemoteFileTransports

/// Raw form input captured from the WebDAV connect UI before it is normalized
/// into a persisted `WebDAVCredential`. Kept intentionally lightweight and
/// value-typed so it can cross actor boundaries freely.
struct WebDAVConnectionConfiguration: Hashable, Sendable {
    var serverURL: String
    var username: String
    var password: String
    var allowsUnencryptedHTTP: Bool
    /// Nil keeps the certificate already stored for the same account, if any.
    var clientCertificate: WebDAVClientCertificate?

    init(
        serverURL: String,
        username: String,
        password: String,
        allowsUnencryptedHTTP: Bool = false,
        clientCertificate: WebDAVClientCertificate? = nil
    ) {
        self.serverURL = serverURL
        self.username = username
        self.password = password
        self.allowsUnencryptedHTTP = allowsUnencryptedHTTP
        self.clientCertificate = clientCertificate
    }
}

/// Persisted credential payload stored as JSON in `CloudTokenStore` under the
/// `webdav` provider namespace. The `serverURL` is always the normalized base
/// URL (http or https, lowercased scheme+host, exactly one trailing slash).
///
/// New fields must be optional: credentials stored by shipped versions lack them.
struct WebDAVCredential: Codable, Hashable, Sendable {
    let serverURL: String
    let username: String
    let password: String
    var clientCertificate: WebDAVClientCertificate?
}

/// A PKCS#12 file and the passphrase that opens it, stored inside its account's
/// `WebDAVCredential` so it has that item's protection and lifetime.
struct WebDAVClientCertificate: Codable, Hashable, Sendable {
    let pkcs12: Data
    let passphrase: String
}

/// Redacted so that no description of a credential or connection can carry the key or passphrase.
extension WebDAVClientCertificate: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "WebDAVClientCertificate" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

extension WebDAVClientCertificate {
    static var unreadableMessage: String {
        String(localized: "KeeForge can't read this certificate file. Choose a PKCS #12 file (.p12 or .pfx).")
    }

    /// Parses the file, which runs its key derivation: call it off the main thread.
    func identity() throws -> WebDAVClientIdentity {
        do {
            return try WebDAVClientIdentity(pkcs12: pkcs12, passphrase: passphrase)
        } catch .wrongPassphrase {
            throw CloudProviderError.unknown(String(localized: "The passphrase doesn't open this certificate file. Check it and try again."))
        } catch .unreadable {
            throw CloudProviderError.unknown(Self.unreadableMessage)
        } catch .noIdentity {
            throw CloudProviderError.unknown(String(localized: "This file has no certificate with a private key. Export both together as a PKCS #12 file."))
        }
    }
}

/// What Settings shows about a stored client certificate. Carries no secret.
struct WebDAVClientCertificateDetails: Hashable, Sendable {
    let name: String?
    let expirationDate: Date?
    let isExpired: Bool

    init(name: String?, expirationDate: Date?, isExpired: Bool) {
        self.name = name
        self.expirationDate = expirationDate
        self.isExpired = isExpired
    }

    init(_ identity: WebDAVClientIdentity) {
        self.init(name: identity.name, expirationDate: identity.notValidAfter, isExpired: identity.isExpired())
    }
}

extension WebDAVCredential {
    /// The username and password the client sends.
    var basic: WebDAVClient.Credential {
        WebDAVClient.Credential(username: username, password: password)
    }
}

extension WebDAVURL {
    /// Stable, secret-free account identifier derived from the normalized base
    /// URL and username: `"webdav-" + SHA256hex(base + "\n" + username).prefix(32)`.
    static func accountId(normalizedBaseURL: URL, username: String) -> String {
        let material = normalizedBaseURL.absoluteString + "\n" + username
        let hex = Data(SHA256.hash(data: Data(material.utf8))).hexString
        return "webdav-" + hex.prefix(32)
    }
}

/// The in-app connection seam used by the WebDAV connect flow (Slice 2 UI).
/// Kept separate from `CloudProvider` so the hosted-OAuth `authenticate(from:)`
/// contract stays untouched; the manual form calls `connect(_:)` instead.
protocol WebDAVConnecting: Sendable {
    func connect(_ configuration: WebDAVConnectionConfiguration) async throws -> CloudAccount
}

/// Viewing, replacing and removing the client certificate of a connected WebDAV account.
protocol WebDAVClientCertificateManaging: Sendable {
    /// Nil when the account has no certificate.
    func clientCertificateDetails(accountId: String) async throws -> WebDAVClientCertificateDetails?
    /// Stores the certificate only once the server has accepted it.
    func setClientCertificate(_ certificate: WebDAVClientCertificate, accountId: String) async throws
    func removeClientCertificate(accountId: String) async throws
}
