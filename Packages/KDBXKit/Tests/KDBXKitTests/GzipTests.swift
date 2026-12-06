import XCTest
import zlib
@testable import KDBXKit

final class GzipTests: XCTestCase {
    private let limit = KDBXContainer.maxDecompressedPayloadSize

    /// Produced by `gzip` outside this codebase.
    func testDecompressesKnownGzipVector() throws {
        let compressed = Data(base64Encoded: "H4sIAAAAAAAC//NOTQ1LLM0pUUgvzavKLFAoS00uyS9SKEiszMlPTOHKycxLNQIAX50mACQAAAA=")!
        let text = String(decoding: try Gzip.decompress(compressed, maxOutputSize: limit), as: UTF8.self)
        XCTAssertEqual(text, "KeeVault gunzip vector payload\nline2")
    }

    /// Python's `zlib.compress` and a raw deflate stream (`wbits=-15`).
    func testFallsBackToZlibAndRawDeflate() throws {
        let expected = Data("KDBXKit compression vector\n".utf8)
        let zlib = Data(base64Encoded: "eJzzdnGK8M4sUUjOzy0oSi0uzszPUyhLTS7JL+ICAIeBCeE=")!
        let raw = Data(base64Encoded: "83ZxivDOLFFIzs8tKEotLs7Mz1MoS00uyS/iAgA=")!
        XCTAssertEqual(try Gzip.decompress(zlib, maxOutputSize: limit), expected)
        XCTAssertEqual(try Gzip.decompress(raw, maxOutputSize: limit), expected)
    }

    func testCompressWritesGzipThatRoundTrips() throws {
        let input = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 % 7) })
        let compressed = try Gzip.compress(input)
        XCTAssertEqual(Array(compressed.prefix(2)), [0x1F, 0x8B])
        XCTAssertLessThan(compressed.count, input.count)
        XCTAssertEqual(try Gzip.decompress(compressed, maxOutputSize: limit), input)
    }

    func testCompressSpansSeveralOutputBuffers() throws {
        var generator = SystemRandomNumberGenerator()
        let input = Data((0..<300_000).map { _ in UInt8.random(in: 0...255, using: &generator) })
        XCTAssertEqual(try Gzip.decompress(try Gzip.compress(input), maxOutputSize: limit), input)
    }

    func testCompressAcceptsASlice() throws {
        let input = Data("slice content".utf8).asSlice
        XCTAssertEqual(try Gzip.decompress(try Gzip.compress(input), maxOutputSize: limit), Data("slice content".utf8))
    }

    // MARK: Parallel chunked compression

    private var chunk: Int { Gzip.compressionChunkSize }

    private func randomData(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    /// Highly compressible but not trivially repetitive: XML-like lines.
    private func compressibleData(_ count: Int) -> Data {
        var data = Data()
        data.reserveCapacity(count + 128)
        var index = 0
        while data.count < count {
            data.append(contentsOf: "\t\t<Entry><String><Key>Title</Key><Value>account \(index % 977)</Value></String></Entry>\n".utf8)
            index += 1
        }
        return data.prefix(count)
    }

    /// Stock zlib inflate with gzip framing only (no fallbacks), so the
    /// output must be one valid gzip stream whose CRC and ISIZE check out.
    private func stockGunzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        XCTAssertEqual(inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)), Z_OK)
        defer { inflateEnd(&stream) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var status: Int32 = Z_OK
        try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            repeat {
                status = buffer.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                output.append(buffer, count: buffer.count - Int(stream.avail_out))
                guard status == Z_OK || status == Z_STREAM_END else {
                    throw KDBXCrypto.CryptoError.decompressionFailed
                }
            } while status != Z_STREAM_END
        }
        XCTAssertEqual(stream.avail_in, 0, "trailing bytes after the gzip member")
        return output
    }

    func testChunkedCompressionRoundTripsThroughStockZlibAndDecompress() throws {
        let inputs: [(String, Data)] = [
            ("empty", Data()),
            ("one byte", Data([0x42])),
            ("random small", randomData(10_000)),
            ("random multi-chunk", randomData(2 * chunk + 12_345)),
            ("compressible exactly one chunk", compressibleData(chunk)),
            ("compressible one chunk plus one byte", compressibleData(chunk + 1)),
            ("compressible exactly three chunks", compressibleData(3 * chunk)),
            ("compressible multi-chunk", compressibleData(5 * chunk + 777)),
            ("zeros multi-chunk", Data(count: 4 * chunk + 3)),
        ]
        for (name, input) in inputs {
            let compressed = try Gzip.compress(input)
            XCTAssertEqual(Array(compressed.prefix(3)), [0x1F, 0x8B, 0x08], name)
            XCTAssertEqual(try stockGunzip(compressed), input, name)
            if !input.isEmpty {
                XCTAssertEqual(try Gzip.decompress(compressed, maxOutputSize: limit), input, name)
                XCTAssertEqual(Gzip.gzipSizeHint(compressed, maxOutputSize: limit), input.count, name)
            }
        }
    }

    func testChunkedCompressionStillCompresses() throws {
        let input = compressibleData(3 * chunk + 100)
        XCTAssertLessThan(try Gzip.compress(input).count, input.count / 10)
    }

    /// The output depends on the input and chunk size only, not on how the
    /// chunks were scheduled.
    func testChunkedCompressionIsDeterministic() throws {
        let input = compressibleData(6 * chunk + 4321) + randomData(chunk / 2)
        let first = try Gzip.compress(input)
        for _ in 0..<5 {
            XCTAssertEqual(try Gzip.compress(input), first)
        }
    }

    /// Chunks deflate into slots of zlib's tight bound; even incompressible
    /// chunks fit, so the conservative retry is not what makes saves work,
    /// and both slot sizes give the same bytes.
    func testIncompressibleChunksFitTightSlots() throws {
        let input = randomData(3 * chunk + 999) + Data(count: 1000) + randomData(chunk)
        let tight = try XCTUnwrap(Gzip.compress(input, slotCapacity: Gzip.tightSlotCapacity))
        XCTAssertEqual(Gzip.compress(input, slotCapacity: Gzip.conservativeSlotCapacity), tight)
        XCTAssertEqual(try Gzip.compress(input), tight)
        XCTAssertEqual(try stockGunzip(tight), input)
    }

    /// A chunk that does not fit its slot fails instead of writing a
    /// truncated stream.
    func testChunkThatOverflowsItsSlotFails() {
        let input = randomData(2 * chunk + 10)
        XCTAssertNil(Gzip.compress(input, slotCapacity: { $0 / 2 }))
        XCTAssertNil(Gzip.compress(Data([1, 2, 3]), slotCapacity: { _ in 0 }))
    }

    /// Tight slots first, then the conservative bound.
    func testSlotCapacitiesAreTightThenConservative() {
        for count in [0, 1, 1000, chunk] {
            XCTAssertEqual(Gzip.slotCapacities.map { $0(count) },
                [Gzip.tightSlotCapacity(count), Gzip.conservativeSlotCapacity(count)])
        }
    }

    /// When a chunk overflows the first slot size, the whole payload is redone
    /// with the next one and comes out as the same bytes.
    func testOverflowingSlotSizeFallsBackToTheNext() throws {
        let input = randomData(2 * chunk + 10)
        let output = try Gzip.compress(input, trying: [{ $0 / 2 }, Gzip.slotCapacities[1]])
        XCTAssertEqual(output, try Gzip.compress(input))
        XCTAssertEqual(try stockGunzip(output), input)
    }

    /// A payload that fits no slot size fails the save instead of writing a
    /// truncated stream.
    func testCompressFailsWhenNoSlotSizeFits() {
        assertThrows(KDBXCrypto.CryptoError.compressionFailed) {
            try Gzip.compress(self.randomData(2 * self.chunk + 10), trying: [{ $0 / 2 }, { _ in 0 }])
        }
    }

    func testRejectsOutputAboveTheLimit() throws {
        let compressed = try Gzip.compress(Data(count: 200_000))
        XCTAssertEqual(try Gzip.decompress(compressed, maxOutputSize: 200_000).count, 200_000)
        assertThrows(KDBXContainer.ParseError.decompressedPayloadTooLarge) {
            try Gzip.decompress(compressed, maxOutputSize: 199_999)
        }
    }

    /// ISIZE only sizes the output buffer: it is capped at the limit, and a
    /// wrong value still decompresses to the real bytes.
    func testSizeHintIsCappedAndNotTrusted() throws {
        let input = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 % 13) })
        let compressed = try Gzip.compress(input)
        XCTAssertEqual(Gzip.gzipSizeHint(compressed, maxOutputSize: limit), 100_000)
        XCTAssertEqual(Gzip.gzipSizeHint(compressed, maxOutputSize: 1000), 1000)
        XCTAssertEqual(Gzip.gzipSizeHint(Data(count: 17), maxOutputSize: limit), 0)
        // Not gzip: no hint, whatever the last four bytes say.
        XCTAssertEqual(Gzip.gzipSizeHint(Data(repeating: 0xFF, count: 64), maxOutputSize: limit), 0)
        // A hint larger than deflate could produce from the input is capped.
        var tiny = Data([0x1F, 0x8B]) + Data(count: 16)
        tiny.replaceSubrange(14..<18, with: Data(littleEndian: UInt32.max))
        XCTAssertEqual(Gzip.gzipSizeHint(tiny, maxOutputSize: limit), 18 * 1032)

        for wrongSize in [UInt32(0), 10, UInt32.max] {
            var lying = compressed
            lying.replaceSubrange((lying.count - 4)..<lying.count, with: Data(littleEndian: wrongSize))
            // The trailer's size is also checked by zlib, so gzip fails and
            // the fallbacks fail too: a wrong hint never yields wrong bytes.
            XCTAssertThrowsError(try Gzip.decompress(lying, maxOutputSize: limit))
        }
    }

    func testRejectsTruncatedStream() throws {
        let compressed = try Gzip.compress(Data(repeating: 0x41, count: 10_000))
        assertThrows(KDBXCrypto.CryptoError.decompressionFailed) {
            try Gzip.decompress(compressed.prefix(compressed.count - 10), maxOutputSize: self.limit)
        }
    }

    func testRejectsGarbage() {
        assertThrows(KDBXCrypto.CryptoError.decompressionFailed) {
            try Gzip.decompress(Data([0x1F, 0x8B, 0x08, 0x00, 0xFF, 0xFF, 0xFF, 0xFF]), maxOutputSize: self.limit)
        }
        assertThrows(KDBXCrypto.CryptoError.decompressionFailed) {
            try Gzip.decompress(Data("<?xml version".utf8), maxOutputSize: self.limit)
        }
    }

    /// An empty result counts as a failure: a KDBX payload is never empty.
    func testEmptyOutputIsAFailure() throws {
        assertThrows(KDBXCrypto.CryptoError.decompressionFailed) {
            try Gzip.decompress(try Gzip.compress(Data()), maxOutputSize: self.limit)
        }
    }
}
