#if os(macOS)
import CryptoKit
import Foundation
import Security

/// An unencrypted OpenSSH private key (`-----BEGIN OPENSSH PRIVATE KEY-----`,
/// the PROTOCOL.key format `ssh-keygen` writes by default) that can sign
/// agent requests: Ed25519, ECDSA P-256/P-384/P-521, and RSA.
///
/// Parsed from bounded attachment bytes and cached only while the same
/// unlocked session offers the identical key file.
struct SSHAgentKey {
    enum Algorithm: Sendable, Equatable {
        case ed25519
        case ecdsaP256
        case ecdsaP384
        case ecdsaP521
        case rsa(bits: Int)

        var displayName: String {
            switch self {
            case .ed25519: "Ed25519"
            case .ecdsaP256: "ECDSA P-256"
            case .ecdsaP384: "ECDSA P-384"
            case .ecdsaP521: "ECDSA P-521"
            case .rsa(let bits): "RSA \(bits)"
            }
        }
    }

    /// `ssh-agent` flags on a sign request (draft-miller-ssh-agent §4.5.1).
    static let rsaSHA256Flag: UInt32 = 0x02
    static let rsaSHA512Flag: UInt32 = 0x04

    let algorithm: Algorithm
    /// The public key in SSH wire format, as `ssh-add -L` prints it base64-encoded.
    let publicKeyBlob: Data
    let comment: String
    private let privateKey: PrivateKey

    private enum PrivateKey {
        case ed25519(Curve25519.Signing.PrivateKey)
        case p256(P256.Signing.PrivateKey)
        case p384(P384.Signing.PrivateKey)
        case p521(P521.Signing.PrivateKey)
        case rsa(SecKey)
    }

    static let maximumFileLength = OpenSSHKeyFile.maximumFileLength

    /// `SHA256:` plus the unpadded base64 digest, matching `ssh-add -l`.
    var fingerprint: String {
        let digest = Data(SHA256.hash(data: publicKeyBlob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    /// Whether `data` starts like a private key file of any format, so an
    /// unsupported one is reported instead of silently ignored.
    static func looksLikePrivateKey(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(128), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if head.hasPrefix("PuTTY-User-Key-File-") {
            return true
        }
        guard head.hasPrefix("-----BEGIN "),
              let firstLine = head.split(whereSeparator: \.isNewline).first
        else { return false }
        return firstLine.hasSuffix("PRIVATE KEY-----")
    }

    init(privateKeyFile: Data) throws {
        guard privateKeyFile.count <= Self.maximumFileLength else {
            throw SSHAgentKeyError.unsupportedFormat
        }
        var outer = SSHWireReader(try OpenSSHKeyFile.decodeArmor(privateKeyFile))
        guard try outer.readBytes(OpenSSHKeyFile.magic.count) == OpenSSHKeyFile.magic else {
            throw SSHAgentKeyError.malformed
        }
        let cipherName = try outer.readString()
        let kdfName = try outer.readString()
        _ = try outer.readString()
        guard try outer.readUInt32() == 1 else { throw SSHAgentKeyError.malformed }
        let publicKeyBlob = try outer.readString()
        let privateSection = try outer.readString()
        guard outer.isAtEnd else { throw SSHAgentKeyError.malformed }
        guard cipherName == Data("none".utf8), kdfName == Data("none".utf8) else {
            throw SSHAgentKeyError.passphraseProtected
        }

        var section = SSHWireReader(privateSection)
        let checkInteger = try section.readUInt32()
        guard try section.readUInt32() == checkInteger else { throw SSHAgentKeyError.malformed }
        let keyType = String(decoding: try section.readString(), as: UTF8.self)
        let (algorithm, privateKey, derivedPublicKeyBlob) = try Self.readPrivateKey(keyType, from: &section)
        let comment = String(decoding: try section.readString(), as: UTF8.self)
        let padding = section.remainingBytes
        guard padding.elementsEqual((0 ..< padding.count).map { UInt8(truncatingIfNeeded: $0 + 1) }),
              derivedPublicKeyBlob == publicKeyBlob
        else { throw SSHAgentKeyError.malformed }

        self.algorithm = algorithm
        self.publicKeyBlob = publicKeyBlob
        self.comment = comment
        self.privateKey = privateKey
    }

    /// The SSH signature blob over `data` (RFC 8709 §6, RFC 5656 §3.1.2,
    /// RFC 8332 §3). `flags` only matters for RSA.
    func signature(for data: Data, flags: UInt32) throws -> Data {
        var writer = SSHWireWriter()
        switch privateKey {
        case .ed25519(let key):
            writer.writeString("ssh-ed25519")
            writer.writeString(try key.signature(for: data))
        case .p256(let key):
            Self.writeECDSASignature(try key.signature(for: data).rawRepresentation, curve: "nistp256", to: &writer)
        case .p384(let key):
            Self.writeECDSASignature(try key.signature(for: data).rawRepresentation, curve: "nistp384", to: &writer)
        case .p521(let key):
            Self.writeECDSASignature(try key.signature(for: data).rawRepresentation, curve: "nistp521", to: &writer)
        case .rsa(let key):
            let (name, algorithm) = try Self.rsaSignatureAlgorithm(flags: flags)
            writer.writeString(name)
            writer.writeString(try Self.rsaSignature(for: data, key: key, algorithm: algorithm))
        }
        return writer.data
    }

    /// Same precedence as OpenSSH's ssh-agent when both flags are set.
    private static func rsaSignatureAlgorithm(flags: UInt32) throws -> (String, SecKeyAlgorithm) {
        if flags & rsaSHA256Flag != 0 {
            return ("rsa-sha2-256", .rsaSignatureMessagePKCS1v15SHA256)
        }
        if flags & rsaSHA512Flag != 0 {
            return ("rsa-sha2-512", .rsaSignatureMessagePKCS1v15SHA512)
        }
        throw SSHAgentKeyError.unsupportedSignatureAlgorithm
    }

    private static func rsaSignature(for data: Data, key: SecKey, algorithm: SecKeyAlgorithm) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, algorithm, data as CFData, &error) else {
            _ = error?.takeRetainedValue()
            throw SSHAgentKeyError.signingFailed
        }
        return signature as Data
    }

    private static func readPrivateKey(
        _ keyType: String,
        from section: inout SSHWireReader
    ) throws -> (Algorithm, PrivateKey, Data) {
        var publicKey = SSHWireWriter()
        publicKey.writeString(keyType)
        switch keyType {
        case "ssh-ed25519":
            let publicBytes = try section.readString()
            let secret = try section.readString()
            // The secret is the 32-byte seed followed by the public key.
            guard publicBytes.count == 32, secret.count == 64, secret.suffix(32) == publicBytes else {
                throw SSHAgentKeyError.malformed
            }
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32))
            guard key.publicKey.rawRepresentation == publicBytes else { throw SSHAgentKeyError.malformed }
            publicKey.writeString(publicBytes)
            return (.ed25519, .ed25519(key), publicKey.data)

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curve = try section.readString()
            let point = try section.readString()
            let scalar = try section.readMPInt()
            guard curve == Data(keyType.dropFirst("ecdsa-sha2-".count).utf8) else {
                throw SSHAgentKeyError.malformed
            }
            publicKey.writeString(curve)
            publicKey.writeString(point)
            let (algorithm, privateKey, derivedPoint) = try ecdsaPrivateKey(keyType, scalar: scalar)
            guard derivedPoint == point else { throw SSHAgentKeyError.malformed }
            return (algorithm, privateKey, publicKey.data)

        case "ssh-rsa":
            let components = RSAComponents(
                modulus: try section.readMPInt(),
                publicExponent: try section.readMPInt(),
                privateExponent: try section.readMPInt(),
                coefficient: try section.readMPInt(),
                prime1: try section.readMPInt(),
                prime2: try section.readMPInt()
            )
            guard components.isUsable, let key = components.secKey() else { throw SSHAgentKeyError.malformed }
            publicKey.writeMPInt(components.publicExponent)
            publicKey.writeMPInt(components.modulus)
            return (.rsa(bits: components.modulusBitCount), .rsa(key), publicKey.data)

        default:
            throw SSHAgentKeyError.unsupportedKeyType(keyType)
        }
    }

    /// The key and the uncompressed public point it derives.
    private static func ecdsaPrivateKey(_ keyType: String, scalar: Data) throws -> (Algorithm, PrivateKey, Data) {
        switch keyType {
        case "ecdsa-sha2-nistp256":
            let key = try P256.Signing.PrivateKey(rawRepresentation: fixedWidth(scalar, 32))
            return (.ecdsaP256, .p256(key), key.publicKey.x963Representation)
        case "ecdsa-sha2-nistp384":
            let key = try P384.Signing.PrivateKey(rawRepresentation: fixedWidth(scalar, 48))
            return (.ecdsaP384, .p384(key), key.publicKey.x963Representation)
        default:
            let key = try P521.Signing.PrivateKey(rawRepresentation: fixedWidth(scalar, 66))
            return (.ecdsaP521, .p521(key), key.publicKey.x963Representation)
        }
    }

    private static func fixedWidth(_ magnitude: Data, _ width: Int) throws -> Data {
        guard magnitude.count <= width else { throw SSHAgentKeyError.malformed }
        return Data(repeating: 0, count: width - magnitude.count) + magnitude
    }

    private static func writeECDSASignature(_ raw: Data, curve: String, to writer: inout SSHWireWriter) {
        let half = raw.count / 2
        var inner = SSHWireWriter()
        inner.writeMPInt(raw.prefix(half))
        inner.writeMPInt(raw.suffix(half))
        writer.writeString("ecdsa-sha2-" + curve)
        writer.writeString(inner.data)
    }
}
#endif
