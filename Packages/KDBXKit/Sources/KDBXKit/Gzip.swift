import Foundation
import zlib

/// The payload compression KDBX calls GZip.
enum Gzip {
    /// Decompresses gzip, falling back to zlib and raw deflate, which some
    /// producers write despite the flag. Output over `maxOutputSize` throws
    /// `decompressedPayloadTooLarge`.
    static func decompress(_ data: Data, maxOutputSize: Int) throws -> Data {
        for windowBits in [MAX_WBITS + 16, MAX_WBITS, -MAX_WBITS] {
            do {
                let output = try inflate(data, windowBits: windowBits, maxOutputSize: maxOutputSize)
                if !output.isEmpty {
                    return output
                }
            } catch KDBXContainer.ParseError.decompressedPayloadTooLarge {
                throw KDBXContainer.ParseError.decompressedPayloadTooLarge
            } catch {
                continue
            }
        }
        throw KDBXCrypto.CryptoError.decompressionFailed
    }

    static func compress(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            MAX_MEM_LEVEL,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else {
            throw KDBXCrypto.CryptoError.compressionFailed
        }
        defer { deflateEnd(&stream) }

        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            return try drain(&stream, failure: .compressionFailed) { deflate(&$0, Z_FINISH) }
        }
    }

    private static func inflate(_ data: Data, windowBits: Int32, maxOutputSize: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw KDBXCrypto.CryptoError.decompressionFailed
        }
        defer { inflateEnd(&stream) }

        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            return try drain(
                &stream,
                capacity: windowBits > MAX_WBITS ? gzipSizeHint(data, maxOutputSize: maxOutputSize) : 0,
                maxOutputSize: maxOutputSize,
                failure: .decompressionFailed
            ) { zlib.inflate(&$0, Z_NO_FLUSH) }
        }
    }

    /// The gzip trailer's ISIZE (the input size mod 2^32), used only to reserve
    /// the output once instead of growing it. It is not trusted: it is 0 unless
    /// `data` starts with the gzip magic, capped at `maxOutputSize` and at
    /// deflate's maximum expansion of the input, and a wrong value only costs
    /// a regrow or spare room.
    static func gzipSizeHint(_ data: Data, maxOutputSize: Int) -> Int {
        guard data.count >= 18, data.starts(with: [0x1F, 0x8B]) else { return 0 }
        let size = data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: $0.count - 4, as: UInt32.self)) }
        let capped = min(Int(size), maxOutputSize)
        return capped / maxDeflateExpansion < data.count ? capped : data.count * maxDeflateExpansion
    }

    /// Deflate cannot expand its input by more than about 1032:1.
    private static let maxDeflateExpansion = 1032

    /// Runs `step` until it reports the end of the stream. Any other result
    /// than progress fails, including a truncated input, which zlib reports
    /// as `Z_BUF_ERROR`.
    private static func drain(
        _ stream: inout z_stream,
        capacity: Int = 0,
        maxOutputSize: Int = .max,
        failure: KDBXCrypto.CryptoError,
        step: (inout z_stream) -> Int32
    ) throws -> Data {
        var output = Data()
        output.reserveCapacity(capacity)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let status = buffer.withUnsafeMutableBufferPointer { buffer in
                stream.next_out = buffer.baseAddress
                stream.avail_out = uInt(buffer.count)
                return step(&stream)
            }
            let produced = buffer.count - Int(stream.avail_out)
            output.append(buffer, count: produced)

            guard output.count <= maxOutputSize else { throw KDBXContainer.ParseError.decompressedPayloadTooLarge }
            if status == Z_STREAM_END {
                return output
            }
            guard status == Z_OK else { throw failure }
        }
    }
}
