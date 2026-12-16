import CryptoKit
import Foundation
import Security

/// An SSH private key from the credential exchange, which carries it as an
/// unencrypted PKCS #8 key, rewritten as the unencrypted OpenSSH key file the
/// Mac SSH agent reads. Only key types the agent signs with are accepted,
/// under the same checks, so an imported key either works there or is not
/// imported. Holds the private key in plaintext.
struct ImportedSSHKey: Sendable, Equatable {
    enum Failure: Error, Equatable {
        /// Not an unencrypted PKCS #8 key, or numbers that are no working key.
        case malformed
        /// A key the agent cannot sign with, such as DSA or a security key.
        case unsupportedKeyType
    }

    /// The name `ssh-keygen` gives a key of this type.
    let fileName: String
    let privateKeyFile: Data
    /// The public key in SSH wire format, as `ssh-add -L` prints it base64-encoded.
    let publicKeyBlob: Data

    /// Several times an RSA 16384 key, the largest the agent takes. Checked
    /// before anything is decoded.
    static let maximumPKCS8Length = 16 * 1024
    static let maximumCommentLength = 1024

    /// `SHA256:` plus the unpadded base64 digest, matching `ssh-add -l`.
    var fingerprint: String {
        let digest = Data(SHA256.hash(data: publicKeyBlob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    init(pkcs8: Data, comment: String) throws {
        guard pkcs8.count <= Self.maximumPKCS8Length, comment.utf8.count <= Self.maximumCommentLength else {
            throw Failure.malformed
        }
        let key = try Self.readPKCS8(pkcs8)

        var section = SSHWireWriter()
        let checkInteger = try SecureRandom.data(count: 4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        section.writeUInt32(checkInteger)
        section.writeUInt32(checkInteger)
        section.writeString(key.type)
        key.writePrivateFields(&section)
        section.writeString(comment)
        var padding: UInt8 = 1
        while section.data.count % 8 != 0 {
            section.writeByte(padding)
            padding += 1
        }

        var container = SSHWireWriter()
        container.writeString("none")
        container.writeString("none")
        container.writeString(Data())
        container.writeUInt32(1)
        container.writeString(key.publicKeyBlob)
        container.writeString(section.data)

        fileName = key.fileName
        privateKeyFile = OpenSSHKeyFile.armor(OpenSSHKeyFile.magic + container.data)
        publicKeyBlob = key.publicKeyBlob
    }

    // MARK: - PKCS #8

    private struct Key {
        let type: String
        let fileName: String
        let publicKeyBlob: Data
        let writePrivateFields: (inout SSHWireWriter) -> Void
    }

    private enum OID {
        static let ed25519 = Data([0x2B, 0x65, 0x70])
        static let ecPublicKey = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
        static let p256 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
        static let p384 = Data([0x2B, 0x81, 0x04, 0x00, 0x22])
        static let p521 = Data([0x2B, 0x81, 0x04, 0x00, 0x23])
        static let rsaEncryption = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
    }

    /// `OneAsymmetricKey` (RFC 5958), which also reads a version 0
    /// `PrivateKeyInfo` (RFC 5208). An encrypted key is a different structure
    /// and fails here.
    private static func readPKCS8(_ der: Data) throws -> Key {
        var outer = DERReader(der)
        var info = DERReader(try outer.read(tag: 0x30))
        guard outer.isAtEnd, [Data(), Data([1])].contains(try info.readUnsignedInteger()) else {
            throw Failure.malformed
        }
        var algorithm = DERReader(try info.read(tag: 0x30))
        let algorithmID = try algorithm.read(tag: 0x06)
        let privateKey = try info.read(tag: 0x04)
        if info.nextTag == 0xA0 {
            _ = try info.read(tag: 0xA0)
        }
        var publicKey: Data?
        if info.nextTag == 0x81 {
            publicKey = try bitStringContents(try info.read(tag: 0x81))
        }
        guard info.isAtEnd else { throw Failure.malformed }

        switch algorithmID {
        case OID.ed25519:
            guard algorithm.isAtEnd else { throw Failure.malformed }
            return try ed25519Key(privateKey, publicKey: publicKey)
        case OID.ecPublicKey:
            let curve = try algorithm.read(tag: 0x06)
            guard algorithm.isAtEnd else { throw Failure.malformed }
            return try ecdsaKey(privateKey, curve: curve, publicKey: publicKey)
        case OID.rsaEncryption:
            if algorithm.isAtEnd == false {
                guard try algorithm.read(tag: 0x05).isEmpty, algorithm.isAtEnd else { throw Failure.malformed }
            }
            return try rsaKey(privateKey)
        default:
            throw Failure.unsupportedKeyType
        }
    }

    /// RFC 8410: the private key is an OCTET STRING holding the 32-byte seed.
    private static func ed25519Key(_ privateKey: Data, publicKey: Data?) throws -> Key {
        var reader = DERReader(privateKey)
        let seed = try reader.read(tag: 0x04)
        guard reader.isAtEnd, seed.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        else { throw Failure.malformed }
        let publicBytes = key.publicKey.rawRepresentation
        guard publicKey.map({ $0 == publicBytes }) ?? true else { throw Failure.malformed }

        var blob = SSHWireWriter()
        blob.writeString("ssh-ed25519")
        blob.writeString(publicBytes)
        return Key(type: "ssh-ed25519", fileName: "id_ed25519", publicKeyBlob: blob.data) { section in
            section.writeString(publicBytes)
            // OpenSSH stores the seed followed by the public key.
            section.writeString(seed + publicBytes)
        }
    }

    /// RFC 5915 `ECPrivateKey` inside the PKCS #8 OCTET STRING.
    private static func ecdsaKey(_ privateKey: Data, curve: Data, publicKey: Data?) throws -> Key {
        var outer = DERReader(privateKey)
        var reader = DERReader(try outer.read(tag: 0x30))
        guard outer.isAtEnd, try reader.readUnsignedInteger() == Data([1]) else { throw Failure.malformed }
        let scalar = Data(try reader.read(tag: 0x04).drop { $0 == 0 })
        if reader.nextTag == 0xA0 {
            var parameters = DERReader(try reader.read(tag: 0xA0))
            guard try parameters.read(tag: 0x06) == curve, parameters.isAtEnd else { throw Failure.malformed }
        }
        var embeddedPoint = publicKey
        if reader.nextTag == 0xA1 {
            var wrapper = DERReader(try reader.read(tag: 0xA1))
            let point = try bitStringContents(try wrapper.read(tag: 0x03))
            guard wrapper.isAtEnd, embeddedPoint.map({ $0 == point }) ?? true else { throw Failure.malformed }
            embeddedPoint = point
        }
        guard reader.isAtEnd else { throw Failure.malformed }

        let name: String
        let point: Data
        do {
            switch curve {
            case OID.p256:
                name = "nistp256"
                point = try P256.Signing.PrivateKey(rawRepresentation: try fixedWidth(scalar, 32)).publicKey.x963Representation
            case OID.p384:
                name = "nistp384"
                point = try P384.Signing.PrivateKey(rawRepresentation: try fixedWidth(scalar, 48)).publicKey.x963Representation
            case OID.p521:
                name = "nistp521"
                point = try P521.Signing.PrivateKey(rawRepresentation: try fixedWidth(scalar, 66)).publicKey.x963Representation
            default:
                throw Failure.unsupportedKeyType
            }
        } catch Failure.unsupportedKeyType {
            throw Failure.unsupportedKeyType
        } catch {
            throw Failure.malformed
        }
        guard embeddedPoint.map({ $0 == point }) ?? true else { throw Failure.malformed }

        let type = "ecdsa-sha2-" + name
        var blob = SSHWireWriter()
        blob.writeString(type)
        blob.writeString(name)
        blob.writeString(point)
        return Key(type: type, fileName: "id_ecdsa", publicKeyBlob: blob.data) { section in
            section.writeString(name)
            section.writeString(point)
            section.writeMPInt(scalar)
        }
    }

    /// RFC 8017 `RSAPrivateKey`, two primes only, checked with the agent's own
    /// test (`RSAComponents`) plus a verification against the public key, so
    /// numbers that disagree with the modulus fail too.
    private static func rsaKey(_ privateKey: Data) throws -> Key {
        var outer = DERReader(privateKey)
        var reader = DERReader(try outer.read(tag: 0x30))
        guard outer.isAtEnd, try reader.readUnsignedInteger().isEmpty else { throw Failure.malformed }
        let modulus = try reader.readUnsignedInteger()
        let publicExponent = try reader.readUnsignedInteger()
        let privateExponent = try reader.readUnsignedInteger()
        let prime1 = try reader.readUnsignedInteger()
        let prime2 = try reader.readUnsignedInteger()
        _ = try reader.readUnsignedInteger()
        _ = try reader.readUnsignedInteger()
        let coefficient = try reader.readUnsignedInteger()
        guard reader.isAtEnd else { throw Failure.malformed }

        let components = RSAComponents(
            modulus: modulus, publicExponent: publicExponent, privateExponent: privateExponent,
            coefficient: coefficient, prime1: prime1, prime2: prime2
        )
        guard components.isUsable, let key = components.secKey(), Self.signsForItsPublicKey(key) else {
            throw Failure.malformed
        }

        var blob = SSHWireWriter()
        blob.writeString("ssh-rsa")
        blob.writeMPInt(publicExponent)
        blob.writeMPInt(modulus)
        return Key(type: "ssh-rsa", fileName: "id_rsa", publicKeyBlob: blob.data) { section in
            for number in [modulus, publicExponent, privateExponent, coefficient, prime1, prime2] {
                section.writeMPInt(number)
            }
        }
    }

    private static func signsForItsPublicKey(_ key: SecKey) -> Bool {
        let message = Data("KeeForge SSH key import".utf8)
        let algorithm = SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256
        var error: Unmanaged<CFError>?
        defer { _ = error?.takeRetainedValue() }
        guard let publicKey = SecKeyCopyPublicKey(key),
              let signature = SecKeyCreateSignature(key, algorithm, message as CFData, &error)
        else { return false }
        return SecKeyVerifySignature(publicKey, algorithm, message as CFData, signature, &error)
    }

    /// A BIT STRING's bits, which for a key are whole bytes.
    private static func bitStringContents(_ contents: Data) throws -> Data {
        guard contents.first == 0 else { throw Failure.malformed }
        return Data(contents.dropFirst())
    }

    private static func fixedWidth(_ magnitude: Data, _ width: Int) throws -> Data {
        guard magnitude.count <= width else { throw Failure.malformed }
        return Data(repeating: 0, count: width - magnitude.count) + magnitude
    }
}

/// Reads the DER elements a PKCS #8 key uses. Every length is checked against
/// what is left, so a crafted key fails instead of reading past its end.
private struct DERReader {
    private let bytes: Data
    private var offset = 0

    init(_ bytes: Data) {
        self.bytes = Data(bytes)
    }

    var isAtEnd: Bool { offset == bytes.count }

    var nextTag: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    mutating func read(tag: UInt8) throws -> Data {
        guard nextTag == tag, offset + 1 < bytes.count else { throw ImportedSSHKey.Failure.malformed }
        offset += 1
        let first = bytes[offset]
        offset += 1
        var length = Int(first)
        if first >= 0x80 {
            // Long form, at most three length bytes, and only where the short form cannot say it.
            let count = Int(first & 0x7F)
            guard (1 ... 3).contains(count), count <= bytes.count - offset, bytes[offset] != 0 else {
                throw ImportedSSHKey.Failure.malformed
            }
            length = bytes[offset ..< offset + count].reduce(0) { $0 << 8 | Int($1) }
            offset += count
            guard length >= 0x80 else { throw ImportedSSHKey.Failure.malformed }
        }
        guard length <= bytes.count - offset else { throw ImportedSSHKey.Failure.malformed }
        defer { offset += length }
        return Data(bytes[offset ..< offset + length])
    }

    /// A non-negative INTEGER as its magnitude, without leading zero bytes.
    mutating func readUnsignedInteger() throws -> Data {
        let contents = try read(tag: 0x02)
        guard let first = contents.first, (first & 0x80) == 0 else { throw ImportedSSHKey.Failure.malformed }
        return Data(contents.drop { $0 == 0 })
    }
}
