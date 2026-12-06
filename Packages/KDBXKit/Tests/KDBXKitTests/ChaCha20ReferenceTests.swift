import Foundation
import XCTest
@testable import KDBXKit

/// The production keystream against the straightforward one-block-at-a-time
/// implementation it replaced, kept here as an oracle. The RFC vectors in
/// `KDBXCryptoTests` pin the first blocks; these cover long buffers, every
/// split across the four-block batch, and counter wraparound.
final class ChaCha20ReferenceTests: XCTestCase {
    private let key = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
    private let nonce = Data((0..<12).map { UInt8(0xC0 + $0) })

    private func pseudoRandomBytes(_ count: Int, seed: UInt64) -> Data {
        var state = seed
        var bytes = [UInt8](repeating: 0, count: count)
        for index in bytes.indices {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            bytes[index] = UInt8(truncatingIfNeeded: state >> 56)
        }
        return Data(bytes)
    }

    /// The oracle itself against RFC 8439 Appendix A.1, test vector #2 (block 1).
    func testReferenceMatchesRFC8439() {
        XCTAssertEqual(
            ReferenceChaCha20.xor(Data(count: 64), key: Data(count: 32), nonce: Data(count: 12), counter: 1).hex,
            "9f07e7be5551387a98ba977c732d080dcb0f29a048e3656912c6533e32ee7aed29b721769ce64e43d57133b074d839d531ed1f28510afb45ace10a1f4b794d6f"
        )
    }

    func testLargeBufferMatchesTheReference() throws {
        let plaintext = pseudoRandomBytes(1024 * 1024 + 77, seed: 1)
        let expected = ReferenceChaCha20.xor(plaintext, key: key, nonce: nonce)
        XCTAssertEqual(try KDBXCrypto.chaCha20(data: plaintext, key: key, nonce: nonce), expected)
        XCTAssertEqual(try KDBXCrypto.chaCha20(data: plaintext.asSlice, key: key, nonce: nonce), expected)
    }

    /// Every split point inside two batches, so each combination of buffered
    /// keystream, whole batches, and a partial tail is exercised.
    func testEverySplitMatchesTheReference() {
        let plaintext = pseudoRandomBytes(1100, seed: 2)
        let expected = ReferenceChaCha20.xor(plaintext, key: key, nonce: nonce)
        for split in 0...600 {
            var stream = KDBXCrypto.ChaCha20Keystream(key: key, nonce: nonce)
            var output = stream.xor(plaintext.subdata(in: 0..<split))
            output += stream.xor(plaintext.subdata(in: split..<plaintext.count))
            XCTAssertEqual(output, expected, "split at \(split)")
        }
    }

    func testRaggedChunksMatchTheReference() {
        let plaintext = pseudoRandomBytes(20_000, seed: 3)
        let expected = ReferenceChaCha20.xor(plaintext, key: key, nonce: nonce)
        var stream = KDBXCrypto.ChaCha20Keystream(key: key, nonce: nonce)
        var output = Data()
        var start = 0
        var length = 1
        while start < plaintext.count {
            let end = min(plaintext.count, start + length)
            output += stream.xor(plaintext.subdata(in: start..<end))
            start = end
            length = (length * 5 + 3) % 700
        }
        XCTAssertEqual(output, expected)
    }

    func testInPlaceMatchesTheReference() {
        let plaintext = pseudoRandomBytes(5000, seed: 4)
        var stream = KDBXCrypto.ChaCha20Keystream(key: key, nonce: nonce)
        var buffer = plaintext
        stream.xorInPlace(&buffer)
        XCTAssertEqual(buffer, ReferenceChaCha20.xor(plaintext, key: key, nonce: nonce))
    }

    /// A batch that starts just below 2^32 wraps its later blocks to 0, 1, ...
    /// exactly as a sequential stream would.
    func testCounterWrapsInsideABatchLikeTheReference() {
        let plaintext = pseudoRandomBytes(64 * 9 + 5, seed: 5)
        for start in [UInt32.max - 3, UInt32.max - 1, UInt32.max] {
            var stream = KDBXCrypto.ChaCha20Keystream(key: key, nonce: nonce, counter: start)
            XCTAssertEqual(
                stream.xor(plaintext),
                ReferenceChaCha20.xor(plaintext, key: key, nonce: nonce, counter: start),
                "counter \(start)"
            )
        }
    }

    /// The caller's buffer is left alone when it still holds a reference.
    func testSharedInputIsNotOverwritten() throws {
        let plaintext = pseudoRandomBytes(1000, seed: 6)
        let copy = plaintext
        _ = try KDBXCrypto.chaCha20(data: plaintext, key: key, nonce: nonce)
        XCTAssertEqual(plaintext, copy)
    }

    func testWipeZeroesTheBufferedKeystream() {
        var stream = KDBXCrypto.ChaCha20Keystream(key: key, nonce: nonce)
        _ = stream.xor(Data(count: 10))
        stream.wipe()
        let mirror = Mirror(reflecting: stream)
        let buffer = try? XCTUnwrap(mirror.children.first { $0.label == "buffer" }?.value as? [UInt8])
        XCTAssertEqual(buffer?.count, 256)
        XCTAssertTrue(buffer?.allSatisfy { $0 == 0 } ?? false)
    }
}

/// The pre-SIMD implementation: one 64-byte block at a time through `[UInt32]`
/// arithmetic. Slow, but simple enough to check by eye against RFC 8439 §2.3.
enum ReferenceChaCha20 {
    static func xor(_ data: Data, key: Data, nonce: Data, counter: UInt32 = 0) -> Data {
        var state = [UInt32](repeating: 0, count: 16)
        state[0] = 0x61707865
        state[1] = 0x3320646e
        state[2] = 0x79622d32
        state[3] = 0x6b206574
        for index in 0..<8 { state[4 + index] = word(key, index) }
        for index in 0..<3 { state[13 + index] = word(nonce, index) }

        let input = [UInt8](data)
        var output = [UInt8](repeating: 0, count: input.count)
        var counter = counter
        var offset = 0
        while offset < input.count {
            let block = self.block(state, counter: counter)
            counter &+= 1
            for index in 0..<min(64, input.count - offset) {
                output[offset + index] = input[offset + index] ^ block[index]
            }
            offset += 64
        }
        return Data(output)
    }

    private static func word(_ data: Data, _ index: Int) -> UInt32 {
        let bytes = [UInt8](data)
        return (0..<4).reduce(0) { $0 | UInt32(bytes[index * 4 + $1]) << (8 * UInt32($1)) }
    }

    private static func block(_ initial: [UInt32], counter: UInt32) -> [UInt8] {
        var state = initial
        state[12] = counter
        var working = state
        for _ in 0..<10 {
            quarterRound(&working, 0, 4, 8, 12)
            quarterRound(&working, 1, 5, 9, 13)
            quarterRound(&working, 2, 6, 10, 14)
            quarterRound(&working, 3, 7, 11, 15)
            quarterRound(&working, 0, 5, 10, 15)
            quarterRound(&working, 1, 6, 11, 12)
            quarterRound(&working, 2, 7, 8, 13)
            quarterRound(&working, 3, 4, 9, 14)
        }
        return (0..<16).flatMap { index -> [UInt8] in
            let word = working[index] &+ state[index]
            return (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * UInt32($0))) }
        }
    }

    private static func quarterRound(_ s: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = (s[d] << 16) | (s[d] >> 16)
        s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = (s[b] << 12) | (s[b] >> 20)
        s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = (s[d] << 8) | (s[d] >> 24)
        s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = (s[b] << 7) | (s[b] >> 25)
    }
}
