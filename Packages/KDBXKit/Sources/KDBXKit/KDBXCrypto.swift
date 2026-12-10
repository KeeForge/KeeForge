import CommonCrypto
import CryptoKit
import Foundation
import KeeForgeTwofish

/// Composite keys and the cryptographic primitives the container uses.
public enum KDBXCrypto {
    public enum CryptoError: Error, Equatable, Sendable {
        case invalidKey
        case encryptionFailed
        case decryptionFailed
        case hmacMismatch
        case unsupportedCipher(Data)
        case unsupportedKDF(KDBXKeyDerivation.Unsupported)
        case compressionFailed
        case decompressionFailed
    }

    // MARK: - Composite Key

    /// The composite key for a password alone: SHA-256 of SHA-256 of its UTF-8
    /// bytes, or SHA-256 of nothing for an empty password.
    public static func compositeKey(password: String) -> SymmetricKey {
        var preKey = Data(capacity: 32)
        defer { SecureWipe.wipe(&preKey) }
        appendPasswordHash(password, to: &preKey)
        return preKey.withUnsafeBytes { SymmetricKey(data: CryptoKit.SHA256.hash(data: $0)) }
    }

    /// The composite key for a password and/or key file:
    /// `SHA256(SHA256(password) || keyFileKey)`, skipping absent parts.
    public static func compositeKey(password: String?, keyFileData: Data?) throws -> SymmetricKey {
        let preKey = try preKey(password: password, keyFileData: keyFileData)
        return preKey.withUnsafeBytes { SymmetricKey(data: CryptoKit.SHA256.hash(data: $0)) }
    }

    /// The concatenated key components `compositeKey` hashes, kept apart so a
    /// hardware challenge-response can be appended first.
    public static func preKey(password: String?, keyFileData: Data?) throws -> SymmetricKey {
        var preKey = Data(capacity: 64)
        defer { SecureWipe.wipe(&preKey) }

        if let password {
            appendPasswordHash(password, to: &preKey)
        }
        if let keyFileData {
            var keyFileKey = try KDBXKeyFile.key(from: keyFileData)
            defer { SecureWipe.wipe(&keyFileKey) }
            preKey.append(keyFileKey)
        }

        return SymmetricKey(data: preKey)
    }

    /// An empty password contributes nothing, as in KeePass.
    private static func appendPasswordHash(_ password: String, to preKey: inout Data) {
        guard !password.isEmpty else { return }
        var passwordBytes = Data(password.utf8)
        defer { SecureWipe.wipe(&passwordBytes) }
        var passwordHash = sha256(passwordBytes)
        defer { SecureWipe.wipe(&passwordHash) }
        preKey.append(passwordHash)
    }

    // MARK: - Hashes

    static func sha256(_ data: Data) -> Data {
        Data(CryptoKit.SHA256.hash(data: data))
    }

    static func sha512(_ data: Data) -> Data {
        Data(CryptoKit.SHA512.hash(data: data))
    }

    static func hmacSHA256(key: Data, data: Data) -> Data {
        Data(CryptoKit.HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    // MARK: - AES-256-CBC

    static func decryptAES256CBC(data: Data, key: Data, iv: Data) throws -> Data {
        guard let output = aes256CBC(CCOperation(kCCDecrypt), data: data, key: key, iv: iv) else {
            throw CryptoError.decryptionFailed
        }
        return output
    }

    static func encryptAES256CBC(data: Data, key: Data, iv: Data) throws -> Data {
        guard let output = aes256CBC(CCOperation(kCCEncrypt), data: data, key: key, iv: iv) else {
            throw CryptoError.encryptionFailed
        }
        return output
    }

    /// Decryption strips PKCS#7 padding here: CommonCrypto on macOS 27 accepts
    /// misaligned input and invalid padding without an error.
    private static func aes256CBC(_ operation: CCOperation, data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES256, iv.count == kCCBlockSizeAES128 else { return nil }
        let decrypting = operation == CCOperation(kCCDecrypt)
        if decrypting {
            guard !data.isEmpty, data.count.isMultiple(of: kCCBlockSizeAES128) else { return nil }
        }

        let outLength = data.count + kCCBlockSizeAES128
        var output = Data(count: outLength)
        var bytesWritten = 0
        let status = output.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(decrypting ? 0 : kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, outLength,
                            &bytesWritten
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = bytesWritten
        if decrypting {
            guard let padding = output.last.map(Int.init), (1...kCCBlockSizeAES128).contains(padding),
                  output.suffix(padding).allSatisfy({ $0 == UInt8(padding) }) else { return nil }
            output.removeLast(padding)
        }
        return output
    }

    // MARK: - Twofish-256-CBC

    static func decryptTwofish256CBC(data: Data, key: Data, iv: Data) throws -> Data {
        do {
            return try TwofishCBC.decrypt(data, key: key, iv: iv)
        } catch {
            throw CryptoError.decryptionFailed
        }
    }

    static func encryptTwofish256CBC(data: Data, key: Data, iv: Data) throws -> Data {
        do {
            return try TwofishCBC.encrypt(data, key: key, iv: iv)
        } catch {
            throw CryptoError.encryptionFailed
        }
    }

    // MARK: - ChaCha20

    /// Raw, unauthenticated ChaCha20, which CryptoKit does not expose. XOR-based,
    /// so encrypting and decrypting are the same operation. The result reuses
    /// `data`'s buffer when the caller hands over its only reference, so a
    /// full-size payload is not copied.
    static func chaCha20(data: consuming Data, key: Data, nonce: Data) throws -> Data {
        guard key.count == ChaCha20Keystream.keyLength, nonce.count == ChaCha20Keystream.nonceLength else {
            throw CryptoError.invalidKey
        }
        var keystream = ChaCha20Keystream(key: key, nonce: nonce)
        defer { keystream.wipe() }
        var output = consume data
        keystream.xorInPlace(&output)
        return output
    }

    /// The one ChaCha20 implementation: the outer cipher and the KDBX 4 inner
    /// random stream both run through it.
    ///
    /// The inner random stream is a single keystream spanning every protected
    /// value in document order, so callers keep one instance alive and feed it
    /// values one at a time; block boundaries fall wherever they fall.
    ///
    /// Keystream is made four blocks at a time, one block per SIMD lane, into a
    /// single buffer that is overwritten in place and zeroed by `wipe()`.
    struct ChaCha20Keystream {
        static let keyLength = 32
        static let nonceLength = 12
        private static let blocksPerBatch = 4
        private static let batchLength = 64 * blocksPerBatch

        private(set) var initialState: [UInt32]
        private var counter: UInt32 = 0
        /// One batch of keystream; bytes before `bufferOffset` are used up.
        private var buffer: [UInt8]
        private var bufferOffset: Int
        private(set) var isWiped = false

        /// `key` and `nonce` must be 32 and 12 bytes. KDBX always starts at
        /// block 0; `counter` exists for test vectors.
        init(key: Data, nonce: Data, counter: UInt32 = 0) {
            precondition(key.count == Self.keyLength && nonce.count == Self.nonceLength)
            var state = [UInt32](repeating: 0, count: 16)
            // "expand 32-byte k"
            state[0] = 0x61707865
            state[1] = 0x3320646e
            state[2] = 0x79622d32
            state[3] = 0x6b206574
            key.withUnsafeBytes { pointer in
                for index in 0..<8 {
                    state[4 + index] = pointer.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self).littleEndian
                }
            }
            nonce.withUnsafeBytes { pointer in
                for index in 0..<3 {
                    state[13 + index] = pointer.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self).littleEndian
                }
            }
            initialState = state
            self.counter = counter
            buffer = [UInt8](repeating: 0, count: Self.batchLength)
            bufferOffset = Self.batchLength
        }

        /// Zeroes the key words and the buffered keystream. Using the stream
        /// afterwards is a programming error and traps.
        mutating func wipe() {
            SecureWipe.wipe(&initialState)
            SecureWipe.wipe(&buffer)
            bufferOffset = buffer.count
            isWiped = true
        }

        mutating func xor(_ data: Data) -> Data {
            precondition(!isWiped)
            var output = Data(count: data.count)
            output.withUnsafeMutableBytes { output in
                data.withUnsafeBytes { input in apply(input, to: output) }
            }
            return output
        }

        /// XORs `data` with the next `data.count` bytes of keystream.
        mutating func xorInPlace(_ data: inout Data) {
            precondition(!isWiped)
            data.withUnsafeMutableBytes { bytes in apply(UnsafeRawBufferPointer(bytes), to: bytes) }
        }

        /// `input` and `output` have the same length and are either the same
        /// memory or disjoint.
        private mutating func apply(_ input: UnsafeRawBufferPointer, to output: UnsafeMutableRawBufferPointer) {
            let total = input.count
            guard total > 0, let source = input.baseAddress, let destination = output.baseAddress else { return }
            var position = 0
            var offset = bufferOffset
            var counter = counter
            buffer.withUnsafeMutableBytes { keystream in
                let keystreamBytes = UnsafeRawBufferPointer(keystream)
                if offset < Self.batchLength {
                    let length = min(total, Self.batchLength - offset)
                    Self.xorBytes(source, keystreamBytes, from: offset, destination, count: length)
                    offset += length
                    position = length
                }
                initialState.withUnsafeBufferPointer { state in
                    while position < total {
                        Self.generateBatch(state: state, counter: counter, into: keystream)
                        counter &+= UInt32(Self.blocksPerBatch)
                        let length = min(total - position, Self.batchLength)
                        Self.xorBytes(source + position, keystreamBytes, from: 0, destination + position, count: length)
                        position += length
                        offset = length
                    }
                }
            }
            bufferOffset = offset
            self.counter = counter
        }

        @inline(__always)
        private static func xorBytes(
            _ input: UnsafeRawPointer,
            _ keystream: UnsafeRawBufferPointer,
            from keystreamOffset: Int,
            _ output: UnsafeMutableRawPointer,
            count: Int
        ) {
            var index = 0
            while index + 16 <= count {
                let a = input.loadUnaligned(fromByteOffset: index, as: SIMD16<UInt8>.self)
                let b = keystream.loadUnaligned(fromByteOffset: keystreamOffset + index, as: SIMD16<UInt8>.self)
                output.storeBytes(of: a ^ b, toByteOffset: index, as: SIMD16<UInt8>.self)
                index += 16
            }
            while index < count {
                let byte = input.load(fromByteOffset: index, as: UInt8.self) ^ keystream[keystreamOffset + index]
                output.storeBytes(of: byte, toByteOffset: index, as: UInt8.self)
                index += 1
            }
        }

        /// Writes blocks `counter` to `counter + 3` (wrapping, as a sequential
        /// stream would) to `output`, which holds `batchLength` bytes. Lane `i`
        /// of each vector is word `n` of block `counter + i`.
        private static func generateBatch(state s: UnsafeBufferPointer<UInt32>, counter: UInt32, into output: UnsafeMutableRawBufferPointer) {
            typealias V = SIMD4<UInt32>
            let counters = V(counter, counter &+ 1, counter &+ 2, counter &+ 3)
            var x0 = V(repeating: s[0]), x1 = V(repeating: s[1]), x2 = V(repeating: s[2]), x3 = V(repeating: s[3])
            var x4 = V(repeating: s[4]), x5 = V(repeating: s[5]), x6 = V(repeating: s[6]), x7 = V(repeating: s[7])
            var x8 = V(repeating: s[8]), x9 = V(repeating: s[9]), x10 = V(repeating: s[10]), x11 = V(repeating: s[11])
            var x12 = counters, x13 = V(repeating: s[13]), x14 = V(repeating: s[14]), x15 = V(repeating: s[15])

            for _ in 0..<10 {
                quarterRound(&x0, &x4, &x8, &x12)
                quarterRound(&x1, &x5, &x9, &x13)
                quarterRound(&x2, &x6, &x10, &x14)
                quarterRound(&x3, &x7, &x11, &x15)
                quarterRound(&x0, &x5, &x10, &x15)
                quarterRound(&x1, &x6, &x11, &x12)
                quarterRound(&x2, &x7, &x8, &x13)
                quarterRound(&x3, &x4, &x9, &x14)
            }

            // Stored straight from the vectors, so no heap copy of the keystream
            // outlives `output`.
            func store(_ lanes: V, word: Int) {
                for block in 0..<blocksPerBatch {
                    output.storeBytes(of: lanes[block].littleEndian, toByteOffset: block * 64 + word * 4, as: UInt32.self)
                }
            }
            store(x0 &+ V(repeating: s[0]), word: 0)
            store(x1 &+ V(repeating: s[1]), word: 1)
            store(x2 &+ V(repeating: s[2]), word: 2)
            store(x3 &+ V(repeating: s[3]), word: 3)
            store(x4 &+ V(repeating: s[4]), word: 4)
            store(x5 &+ V(repeating: s[5]), word: 5)
            store(x6 &+ V(repeating: s[6]), word: 6)
            store(x7 &+ V(repeating: s[7]), word: 7)
            store(x8 &+ V(repeating: s[8]), word: 8)
            store(x9 &+ V(repeating: s[9]), word: 9)
            store(x10 &+ V(repeating: s[10]), word: 10)
            store(x11 &+ V(repeating: s[11]), word: 11)
            store(x12 &+ counters, word: 12)
            store(x13 &+ V(repeating: s[13]), word: 13)
            store(x14 &+ V(repeating: s[14]), word: 14)
            store(x15 &+ V(repeating: s[15]), word: 15)
        }

        @inline(__always)
        private static func quarterRound(
            _ a: inout SIMD4<UInt32>, _ b: inout SIMD4<UInt32>, _ c: inout SIMD4<UInt32>, _ d: inout SIMD4<UInt32>
        ) {
            a &+= b; d ^= a; d = (d &<< 16) | (d &>> 16)
            c &+= d; b ^= c; b = (b &<< 12) | (b &>> 20)
            a &+= b; d ^= a; d = (d &<< 8) | (d &>> 24)
            c &+= d; b ^= c; b = (b &<< 7) | (b &>> 25)
        }
    }
}
