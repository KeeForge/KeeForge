import Foundation
import Security

/// Why a PKCS#12 file could not be turned into a client identity.
public enum WebDAVClientIdentityError: Error, Equatable, Sendable {
    /// The passphrase does not open the file.
    case wrongPassphrase
    /// The data is not a PKCS#12 file the system can read.
    case unreadable
    /// The file holds no certificate with its private key.
    case noIdentity
}

/// A client certificate with its private key, imported from a PKCS#12 file for mutual TLS.
/// The key stays in process memory: importing never writes to a keychain.
/// Unchecked because the SDK does not mark the immutable `SecIdentity` `Sendable`.
public struct WebDAVClientIdentity: @unchecked Sendable {
    /// The certificate's own short description, normally its common name.
    public let name: String?
    public let notValidAfter: Date?

    let identity: SecIdentity
    /// The file's other certificates, sent so the server can build the chain.
    let intermediates: [SecCertificate]

    public init(pkcs12: Data, passphrase: String) throws(WebDAVClientIdentityError) {
        let options: [CFString: Any] = [
            kSecImportExportPassphrase: passphrase,
            // Without this, macOS imports the key into the login keychain.
            kSecImportToMemoryOnly: true,
        ]
        var imported: CFArray?
        switch SecPKCS12Import(pkcs12 as CFData, options as CFDictionary, &imported) {
        case errSecSuccess: break
        case errSecAuthFailed, errSecPkcs12VerifyFailure: throw .wrongPassphrase
        default: throw .unreadable
        }

        let items = imported as? [[String: Any]] ?? []
        guard let item = items.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let value = item[kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID() else {
            throw .noIdentity
        }
        // Checked above; Swift has no failable cast to a Core Foundation type.
        let identity = unsafeDowncast(value as AnyObject, to: SecIdentity.self)
        var leaf: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf else {
            throw .noIdentity
        }

        self.identity = identity
        let chain = item[kSecImportItemCertChain as String] as? [SecCertificate] ?? []
        intermediates = chain.filter { !CFEqual($0, leaf) }
        name = SecCertificateCopySubjectSummary(leaf) as String?
        notValidAfter = SecCertificateCopyNotValidAfterDate(leaf) as Date?
    }

    public func isExpired(at date: Date = .now) -> Bool {
        notValidAfter.map { $0 < date } ?? false
    }

    var urlCredential: URLCredential {
        // URLSession crashes on an empty certificate array; nil means none.
        URLCredential(
            identity: identity,
            certificates: intermediates.isEmpty ? nil : intermediates,
            persistence: .none
        )
    }
}
