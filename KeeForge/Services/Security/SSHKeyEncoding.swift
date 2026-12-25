import Foundation
import Security

/// The SSH key encodings the macOS agent and the credential exchange import
/// share: the wire format, RSA key numbers, and the errors reading them.
enum SSHAgentKeyError: Error, Equatable {
    /// Not an OpenSSH private key file (PEM, PKCS#8, PuTTY, or anything else).
    case unsupportedFormat
    /// An OpenSSH key sealed with a passphrase.
    case passphraseProtected
    case unsupportedKeyType(String)
    /// RSA signatures need the SHA-2 flags; SHA-1 (`ssh-rsa`) is refused.
    case unsupportedSignatureAlgorithm
    case malformed
    case signingFailed
}

/// The armored OpenSSH private key file (`-----BEGIN OPENSSH PRIVATE KEY-----`,
/// PROTOCOL.key) that `ssh-keygen` writes by default.
enum OpenSSHKeyFile {
    static let header = "-----BEGIN OPENSSH PRIVATE KEY-----"
    static let footer = "-----END OPENSSH PRIVATE KEY-----"
    static let magic = Data("openssh-key-v1\0".utf8)

    /// Several times the largest key the agent takes, an armored RSA 16384
    /// one of about 13 KiB. Checked before anything is decoded, so what a
    /// file that merely starts like a key can make a request do stays small.
    static let maximumFileLength = 64 * 1024

    static func decodeArmor(_ file: Data) throws -> Data {
        guard let text = String(data: file, encoding: .utf8) else {
            throw SSHAgentKeyError.unsupportedFormat
        }
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let begin = lines.firstIndex(of: header) else {
            throw SSHAgentKeyError.unsupportedFormat
        }
        guard let end = lines[(begin + 1)...].firstIndex(of: footer),
              let body = Data(base64Encoded: lines[(begin + 1) ..< end].joined())
        else { throw SSHAgentKeyError.malformed }
        return body
    }

    /// Base64 in 70-character lines between the markers, as `ssh-keygen` writes it.
    static func armor(_ body: Data) -> Data {
        let encoded = Array(body.base64EncodedString())
        let lines = stride(from: 0, to: encoded.count, by: 70).map {
            String(encoded[$0 ..< min($0 + 70, encoded.count)])
        }
        return Data(([header] + lines + [footer]).joined(separator: "\n").appending("\n").utf8)
    }

    /// The public key in SSH wire format. The container keeps it outside the
    /// encrypted section, so a passphrase-protected file has one too.
    static func publicKeyBlob(of file: Data) -> Data? {
        guard file.count <= maximumFileLength, let body = try? decodeArmor(file) else { return nil }
        var reader = SSHWireReader(body)
        guard (try? reader.readBytes(magic.count)) == magic,
              (try? reader.readString()) != nil,
              (try? reader.readString()) != nil,
              (try? reader.readString()) != nil,
              (try? reader.readUInt32()) == 1,
              let publicKey = try? reader.readString(),
              publicKey.isEmpty == false
        else { return nil }
        return publicKey
    }
}

/// The RSA fields of an OpenSSH private key, as unsigned big-endian magnitudes.
struct RSAComponents {
    let modulus: Data
    let publicExponent: Data
    let privateExponent: Data
    /// q⁻¹ mod p.
    let coefficient: Data
    let prime1: Data
    let prime2: Data

    /// OpenSSH's own limits (`SSH_RSA_MINIMUM_MODULUS_SIZE`,
    /// `SSHBUF_MAX_BIGNUM`). The upper one also bounds the arithmetic below:
    /// a crafted attachment must not be able to pin a socket thread.
    static let modulusBitRange = 1024 ... 16384

    var isUsable: Bool {
        [modulus, publicExponent, privateExponent, coefficient, prime1, prime2].allSatisfy {
            $0.isEmpty == false && $0.count <= modulus.count
        }
            && prime1 != Data([1]) && prime2 != Data([1])
            && Self.modulusBitRange.contains(modulusBitCount)
    }

    var modulusBitCount: Int {
        guard let first = modulus.first else { return 0 }
        return modulus.count * 8 - first.leadingZeroBitCount
    }

    /// The signing key, or `nil` if these numbers are not a working RSA key.
    /// `SecKeyCreateWithData` imports any numbers; only a private-key
    /// operation checks them, so one test signature here makes a broken key
    /// fail parsing (unsupported in Settings) rather than every sign request.
    func secKey() -> SecKey? {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1DER() as CFData, attributes as CFDictionary, &error),
              SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data() as CFData, &error) != nil
        else {
            _ = error?.takeRetainedValue()
            return nil
        }
        return key
    }

    /// PKCS#1 `RSAPrivateKey`, the only RSA private-key encoding
    /// `SecKeyCreateWithData` takes. OpenSSH stores no CRT exponents, so they
    /// are derived here: d mod (p − 1) and d mod (q − 1).
    private func pkcs1DER() -> Data {
        let exponent1 = BigUnsigned.remainder(privateExponent, modulo: BigUnsigned.decremented(prime1))
        let exponent2 = BigUnsigned.remainder(privateExponent, modulo: BigUnsigned.decremented(prime2))
        let integers = [
            Data([0]), modulus, publicExponent, privateExponent,
            prime1, prime2, exponent1, exponent2, coefficient,
        ]
        return DER.element(tag: 0x30, contents: integers.reduce(into: Data()) { $0.append(DER.integer($1)) })
    }
}

/// Just enough DER for a PKCS#1 private key: SEQUENCE and unsigned INTEGER.
private enum DER {
    static func integer(_ magnitude: Data) -> Data {
        var contents = Data(magnitude.drop { $0 == 0 })
        if contents.first.map({ ($0 & 0x80) != 0 }) ?? true {
            contents.insert(0, at: 0)
        }
        return element(tag: 0x02, contents: contents)
    }

    static func element(tag: UInt8, contents: Data) -> Data {
        var encoded = Data([tag])
        if contents.count < 0x80 {
            encoded.append(UInt8(contents.count))
        } else {
            var length = contents.count
            var lengthBytes: [UInt8] = []
            while length > 0 {
                lengthBytes.insert(UInt8(truncatingIfNeeded: length), at: 0)
                length >>= 8
            }
            encoded.append(0x80 | UInt8(lengthBytes.count))
            encoded.append(contentsOf: lengthBytes)
        }
        encoded.append(contents)
        return encoded
    }
}

/// Unsigned big-endian arithmetic for the two RSA CRT exponents.
private enum BigUnsigned {
    /// `value mod modulus` by shift-and-subtract over 32-bit limbs. `modulus`
    /// must be non-zero.
    static func remainder(_ value: Data, modulo modulus: Data) -> Data {
        let divisor = limbs(modulus)
        var remainder = [UInt32](repeating: 0, count: divisor.count + 1)
        for byte in value {
            for bit in (0 ..< 8).reversed() {
                var carry = UInt32((byte >> UInt8(bit)) & 1)
                for index in remainder.indices {
                    let shiftedOut = remainder[index] >> 31
                    remainder[index] = remainder[index] << 1 | carry
                    carry = shiftedOut
                }
                if isGreaterOrEqual(remainder, divisor) {
                    subtract(divisor, from: &remainder)
                }
            }
        }
        var bytes = Data()
        for limb in remainder.reversed() {
            bytes.append(contentsOf: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: limb >> $0) })
        }
        return Data(bytes.drop { $0 == 0 })
    }

    /// `value − 1`; `value` must be non-zero.
    static func decremented(_ value: Data) -> Data {
        var bytes = [UInt8](value)
        for index in bytes.indices.reversed() {
            if bytes[index] > 0 {
                bytes[index] -= 1
                break
            }
            bytes[index] = 0xFF
        }
        return Data(bytes)
    }

    private static func limbs(_ magnitude: Data) -> [UInt32] {
        var limbs = [UInt32](repeating: 0, count: max(1, (magnitude.count + 3) / 4))
        for (offset, byte) in magnitude.reversed().enumerated() {
            limbs[offset / 4] |= UInt32(byte) << UInt32(8 * (offset % 4))
        }
        return limbs
    }

    private static func isGreaterOrEqual(_ lhs: [UInt32], _ rhs: [UInt32]) -> Bool {
        for index in lhs.indices.reversed() {
            let right = index < rhs.count ? rhs[index] : 0
            if lhs[index] != right {
                return lhs[index] > right
            }
        }
        return true
    }

    private static func subtract(_ rhs: [UInt32], from lhs: inout [UInt32]) {
        var borrow: UInt64 = 0
        for index in lhs.indices {
            let right = UInt64(index < rhs.count ? rhs[index] : 0) + borrow
            let left = UInt64(lhs[index])
            lhs[index] = UInt32(truncatingIfNeeded: left &- right)
            borrow = left < right ? 1 : 0
        }
    }
}

/// Reads the SSH wire encoding (RFC 4251 §5).
struct SSHWireReader {
    private let bytes: Data
    private var offset = 0

    init(_ bytes: Data) {
        self.bytes = Data(bytes)
    }

    var isAtEnd: Bool { offset == bytes.count }

    var remainingBytes: Data { Data(bytes[offset...]) }

    mutating func readByte() throws -> UInt8 {
        guard offset < bytes.count else { throw SSHAgentKeyError.malformed }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUInt32() throws -> UInt32 {
        try readBytes(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= bytes.count - offset else { throw SSHAgentKeyError.malformed }
        defer { offset += count }
        return Data(bytes[offset ..< offset + count])
    }

    mutating func readString() throws -> Data {
        let length = try readUInt32()
        return try readBytes(Int(length))
    }

    /// A non-negative mpint as its magnitude, without leading zero bytes.
    mutating func readMPInt() throws -> Data {
        let encoded = try readString()
        if let first = encoded.first, (first & 0x80) != 0 {
            throw SSHAgentKeyError.malformed
        }
        return Data(encoded.drop { $0 == 0 })
    }
}

/// Writes the SSH wire encoding (RFC 4251 §5).
struct SSHWireWriter {
    private(set) var data = Data()

    mutating func writeByte(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeUInt32(_ value: UInt32) {
        data.append(contentsOf: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) })
    }

    mutating func writeString(_ value: Data) {
        writeUInt32(UInt32(value.count))
        data.append(value)
    }

    mutating func writeString(_ value: String) {
        writeString(Data(value.utf8))
    }

    /// A non-negative mpint from an unsigned big-endian magnitude.
    mutating func writeMPInt(_ magnitude: Data) {
        var encoded = Data(magnitude.drop { $0 == 0 })
        if let first = encoded.first, (first & 0x80) != 0 {
            encoded.insert(0, at: 0)
        }
        writeString(encoded)
    }
}
