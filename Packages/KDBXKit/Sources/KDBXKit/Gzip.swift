import Dispatch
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

    /// The size of the pieces `compress` deflates independently. The output
    /// depends on this and the input only, never on the number of threads.
    static let compressionChunkSize = 1024 * 1024

    /// Writes one gzip member at zlib's default level, deflating 1 MiB chunks
    /// in parallel, the way pigz does without its dictionary carry-over: each
    /// chunk is a raw deflate stream of its own, ended with a full flush (byte
    /// aligned, so the next chunk's blocks follow directly) and the last one
    /// with the final block. Behind a 10-byte gzip header and in front of the
    /// CRC-32 (per-chunk values combined) and ISIZE trailer, the concatenation
    /// is one ordinary gzip stream that any inflater reads.
    ///
    /// Memory: one output buffer is reserved up front with a worst-case slot
    /// per chunk, and every chunk deflates straight into its own slot, so no
    /// chunk keeps a buffer of its own. The slots are then moved together and
    /// the buffer shrunk to the result. Reserved pages that are never written
    /// are not resident, so the peak is about one compressed payload plus one
    /// deflate state per running chunk. Nothing copies the input.
    static func compress(_ data: Data) throws -> Data {
        try compress(data, trying: slotCapacities)
    }

    /// The slot sizes `compress` tries in order. Slots of zlib's tight bound
    /// keep the compaction from touching more than the result. That bound is
    /// documented for memLevel 8, so if a chunk ever overflows its slot the
    /// whole payload is redone with slots of the conservative bound before
    /// the save fails.
    static let slotCapacities: [@Sendable (Int) -> Int] = [tightSlotCapacity, conservativeSlotCapacity]

    /// `compress` with the first of `slotCapacities` whose slots every chunk fits.
    static func compress(_ data: Data, trying slotCapacities: [@Sendable (Int) -> Int]) throws -> Data {
        for slotCapacity in slotCapacities {
            if let output = compress(data, slotCapacity: slotCapacity) {
                return output
            }
        }
        throw KDBXCrypto.CryptoError.compressionFailed
    }

    /// `compress` with slots of `slotCapacity(chunk size)` bytes, or nil if
    /// zlib fails or a chunk does not fit its slot.
    static func compress(_ data: Data, slotCapacity: (Int) -> Int) -> Data? {
        let chunkSize = compressionChunkSize
        let chunkCount = max(1, (data.count + chunkSize - 1) / chunkSize)
        var slotOffsets = [Int](repeating: 0, count: chunkCount + 1)
        slotOffsets[0] = headerSize
        for index in 0..<chunkCount {
            slotOffsets[index + 1] = slotOffsets[index] + slotCapacity(min(chunkSize, data.count - index * chunkSize))
        }
        let capacity = slotOffsets[chunkCount] + trailerSize
        guard let base = malloc(capacity) else { return nil }
        var owned = true
        defer { if owned { free(base) } }

        // -1 marks a chunk zlib failed on or that did not fit its slot.
        var produced = [Int](repeating: -1, count: chunkCount)
        var checksums = [uLong](repeating: 0, count: chunkCount)
        data.withUnsafeBytes { input in
            produced.withUnsafeMutableBufferPointer { produced in
                checksums.withUnsafeMutableBufferPointer { checksums in
                    let buffers = ChunkBuffers(
                        input: input,
                        output: base,
                        slotOffsets: slotOffsets,
                        produced: produced,
                        checksums: checksums
                    )
                    DispatchQueue.concurrentPerform(iterations: chunkCount) { index in
                        let lower = index * chunkSize
                        let chunk = UnsafeRawBufferPointer(
                            rebasing: buffers.input[lower..<min(buffers.input.count, lower + chunkSize)]
                        )
                        let bytes = chunk.bindMemory(to: Bytef.self).baseAddress
                        let slotStart = buffers.slotOffsets[index]
                        let slotEnd = buffers.slotOffsets[index + 1]
                        buffers.checksums[index] = crc32(0, bytes, uInt(chunk.count))
                        buffers.produced[index] = rawDeflate(
                            bytes,
                            count: chunk.count,
                            into: (buffers.output + slotStart).assumingMemoryBound(to: Bytef.self),
                            capacity: slotEnd - slotStart,
                            isLast: index == chunkCount - 1
                        )
                    }
                }
            }
        }
        guard !produced.contains(-1) else { return nil }

        var checksum = checksums[0]
        for index in 1..<chunkCount {
            checksum = crc32_combine(checksum, checksums[index], min(chunkSize, data.count - index * chunkSize))
        }

        // Magic, deflate, no flags, no modification time, no extra flags,
        // unknown OS.
        let header: [UInt8] = [0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF]
        base.copyMemory(from: header, byteCount: headerSize)
        // Slots only move down (each starts at or after the end of the bytes
        // before it), so memmove in index order never overwrites a slot it
        // has yet to move.
        var length = headerSize
        for index in 0..<chunkCount {
            if slotOffsets[index] != length {
                memmove(base + length, base + slotOffsets[index], produced[index])
            }
            length += produced[index]
        }
        // storeBytes allows unaligned stores (SE-0349).
        base.storeBytes(of: UInt32(truncatingIfNeeded: checksum).littleEndian, toByteOffset: length, as: UInt32.self)
        base.storeBytes(of: UInt32(truncatingIfNeeded: data.count).littleEndian, toByteOffset: length + 4, as: UInt32.self)
        length += trailerSize

        // Give back the pages past the result; a large block shrinks in place.
        // A failed realloc leaves `base` as it was.
        var result = base
        if let shrunk = realloc(base, length) {
            result = shrunk
        }
        owned = false
        return Data(bytesNoCopy: result, count: length, deallocator: .free)
    }

    private static let headerSize = 10
    private static let trailerSize = 8

    /// Room for one chunk's raw deflate output: zlib's tight `compressBound`
    /// (which also counts a 6-byte zlib wrapper raw deflate does not write),
    /// plus the empty stored block a full flush ends with and some margin.
    static func tightSlotCapacity(_ count: Int) -> Int {
        Int(compressBound(uLong(count))) + 64
    }

    /// Room for one chunk's raw deflate output under zlib's conservative
    /// `deflateBound` for memLevel 9 (stored blocks at worst), plus the same
    /// flush block and margin.
    static func conservativeSlotCapacity(_ count: Int) -> Int {
        count + (count + 7) / 8 + (count + 63) / 64 + 5 + 64
    }

    /// The buffers `compress` shares with its concurrent iterations. Sound
    /// because they outlive `concurrentPerform`, the input is only read, and
    /// each iteration writes only its own slot of `output`, `produced` and
    /// `checksums`.
    private struct ChunkBuffers: @unchecked Sendable {
        let input: UnsafeRawBufferPointer
        let output: UnsafeMutableRawPointer
        let slotOffsets: [Int]
        let produced: UnsafeMutableBufferPointer<Int>
        let checksums: UnsafeMutableBufferPointer<uLong>
    }

    /// Deflates one chunk as raw deflate at the default level into `output`,
    /// returning the bytes written, or -1 if zlib fails or `capacity` runs out.
    private static func rawDeflate(
        _ bytes: UnsafePointer<Bytef>?,
        count: Int,
        into output: UnsafeMutablePointer<Bytef>,
        capacity: Int,
        isLast: Bool
    ) -> Int {
        var stream = z_stream()
        guard deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            MAX_MEM_LEVEL,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else {
            return -1
        }
        defer { deflateEnd(&stream) }

        stream.next_in = UnsafeMutablePointer(mutating: bytes)
        stream.avail_in = uInt(count)
        stream.next_out = output
        stream.avail_out = uInt(capacity)
        let status = deflate(&stream, isLast ? Z_FINISH : Z_FULL_FLUSH)
        // Z_FINISH is done when it returns Z_STREAM_END. A full flush is done
        // when it returns Z_OK with all input consumed and room left over; a
        // full slot could mean output is still pending.
        let done = isLast
            ? status == Z_STREAM_END
            : status == Z_OK && stream.avail_in == 0 && stream.avail_out > 0
        return done ? capacity - Int(stream.avail_out) : -1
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
