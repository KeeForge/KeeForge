import CryptoKit
@testable import KDBXKit
import Foundation
import KDBXXML

/// Composite key and KDF policy shared by every generated database.
struct BenchmarkKey: Sendable {
    let compositeKey = KDBXCrypto.compositeKey(password: "benchmark-password")
    let policy = KDFExecutionPolicy(maxPeakMemoryBytes: 1 << 32, maxTotalWorkBytes: 1 << 42, maxParallelism: 256)

    func derive(_ parameters: KDBXVariantMap) throws -> Data {
        try KDBXKeyDerivation.deriveKey(compositeKey: compositeKey, parameters: parameters, policy: policy)
    }
}

/// A timed step. `id` is stable across versions so JSON results compare;
/// `label` is for the markdown table.
struct Phase: Hashable, Sendable {
    let id: String
    let label: String

    static let openHeader = Phase(id: "open.header", label: "header parse + SHA-256")
    static let openKDF = Phase(id: "open.kdf", label: "KDF (cheap)")
    static let openHMAC = Phase(id: "open.hmac", label: "HMAC block verify")
    static let openDecrypt = Phase(id: "open.decrypt", label: "outer decrypt")
    static let openGunzip = Phase(id: "open.gunzip", label: "gunzip")
    static let openInnerHeader = Phase(id: "open.innerHeader", label: "inner header + XML copy")
    static let openDocument = Phase(id: "open.document", label: "XML -> KDBXDocument")
    static let openModel = Phase(id: "open.model", label: "app model (KDBXParser.model)")
    static let openSearchIndex = Phase(id: "open.searchIndex", label: "EntrySearchIndex")
    static let openTotal = Phase(id: "open.total", label: "**total (phases above)**")
    static let openPublic = Phase(id: "open.public", label: "check: KDBXParser.parse + index (warm-up run)")

    static let saveDocument = Phase(id: "save.document", label: "model -> KDBXDocument (KDBXWriter)")
    static let saveSerialize = Phase(id: "save.serialize", label: "XML serialize")
    static let saveInnerHeader = Phase(id: "save.innerHeader", label: "inner header + concat")
    static let saveGzip = Phase(id: "save.gzip", label: "gzip")
    static let saveKDF = Phase(id: "save.kdf", label: "KDF (cheap)")
    static let saveEncrypt = Phase(id: "save.encrypt", label: "outer encrypt")
    static let saveHMAC = Phase(id: "save.hmac", label: "outer header + HMAC blocks")
    static let saveTotal = Phase(id: "save.total", label: "**total (phases above)**")
    static let savePublic = Phase(id: "save.public", label: "check: KDBXWriter.write (warm-up run)")
}

struct PhaseSamples {
    private(set) var order: [Phase] = []
    private(set) var samples: [Phase: [Double]] = [:]

    mutating func add(_ phase: Phase, _ ms: Double) {
        if samples[phase] == nil { order.append(phase) }
        samples[phase, default: []].append(ms)
    }

    func median(_ phase: Phase) -> Double? {
        guard let values = samples[phase]?.sorted(), !values.isEmpty else { return nil }
        let mid = values.count / 2
        return values.count % 2 == 1 ? values[mid] : (values[mid - 1] + values[mid]) / 2
    }
}

func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func milliseconds(since start: UInt64) -> Double { Double(nowNs() - start) / 1e6 }

@discardableResult
func timed<T>(_ phase: Phase, _ samples: inout PhaseSamples, _ body: () throws -> T) rethrows -> T {
    let start = nowNs()
    let result = try body()
    samples.add(phase, milliseconds(since: start))
    return result
}

struct Opened {
    let header: KDBXContainer.Header
    let rootGroup: KPGroup
    let meta: KPMeta
    let sessionKey: SymmetricKey
}

/// The steps of `KDBXContainer.readKDBX4` and `KDBXParser.parse`, one by one.
func openPhased(_ data: Data, key: BenchmarkKey, samples: inout PhaseSamples) throws -> Opened {
    var reader = DataReader(data: data)
    var header = try timed(.openHeader, &samples) { () throws -> KDBXContainer.Header in
        guard case .kdbx4(let minor) = try KDBXContainer.parseVersion(from: &reader) else {
            throw BenchmarkError("generated database is not KDBX 4")
        }
        var header = try KDBXContainer.parseOuterHeader(&reader)
        header.formatVersion = .kdbx4(minor: minor)
        header.headerData = data.prefix(reader.offset)
        guard KDBXContainer.constantTimeEqual(try reader.readBytes(32), KDBXCrypto.sha256(header.headerData)) else {
            throw BenchmarkError("header hash mismatch")
        }
        return header
    }
    let storedHMAC = try reader.readBytes(32)
    let transformedKey = try timed(.openKDF, &samples) { try key.derive(header.kdfParameters) }
    var keys = KDBXContainer.MasterKeys(masterSeed: header.masterSeed, transformedKey: transformedKey)
    defer { keys.wipe() }
    guard KDBXContainer.constantTimeEqual(storedHMAC, keys.headerHMAC(for: header.headerData)) else {
        throw BenchmarkError("header HMAC mismatch")
    }
    let encrypted = try timed(.openHMAC, &samples) {
        try KDBXContainer.readHMACBlocks(reader: &reader, baseKey: keys.hmacBaseKey)
    }
    let cipher = try KDBXOuterCipher.require(uuid: header.cipherID)
    let decrypted = try timed(.openDecrypt, &samples) {
        try cipher.decrypt(data: encrypted, key: keys.masterKey, iv: header.encryptionIV)
    }
    let payload = try timed(.openGunzip, &samples) {
        try Gzip.decompress(decrypted, maxOutputSize: KDBXContainer.maxDecompressedPayloadSize)
    }
    let xml = try timed(.openInnerHeader, &samples) { () throws -> Data in
        var inner = DataReader(data: payload)
        try KDBXContainer.parseInnerHeader(&inner, into: &header)
        return payload.subdata(in: inner.offset..<payload.count)
    }
    let document = try timed(.openDocument, &samples) {
        try KDBXDocument.read(xml: xml, innerStreamID: header.innerStreamID, innerStreamKey: header.innerStreamKey)
    }
    let sessionKey = SymmetricKey(size: .bits256)
    let model = timed(.openModel, &samples) { KDBXParser.model(from: document, sessionKey: sessionKey) }
    let entries = model.rootGroup.allEntries
    _ = timed(.openSearchIndex, &samples) { EntrySearchIndex(entries: entries) }
    return Opened(header: header, rootGroup: model.rootGroup, meta: model.meta, sessionKey: sessionKey)
}

/// The steps of `KDBXWriter.write` and `KDBXContainerWriter.seal`, one by one.
func savePhased(_ opened: Opened, key: BenchmarkKey, samples: inout PhaseSamples) throws -> Data {
    let header = try KDBXContainerWriter.prepareHeader(.reuse(opened.header), requiredMinorVersion: 0)
    let document = try timed(.saveDocument, &samples) {
        try KDBXWriter.document(rootGroup: opened.rootGroup, meta: opened.meta, sessionKey: opened.sessionKey)
    }
    let xml = try timed(.saveSerialize, &samples) {
        try document.serialized(innerStream: .chaCha20, innerStreamKey: header.innerStreamKey)
    }
    let payload = timed(.saveInnerHeader, &samples) { () -> Data in
        var data = Data()
        func field(_ id: UInt8, _ value: Data) {
            data.append(id)
            data.appendLittleEndian(UInt32(value.count))
            data.append(value)
        }
        field(KDBXContainer.InnerHeaderField.innerRandomStreamID.rawValue, Data(littleEndian: header.innerStreamID))
        field(KDBXContainer.InnerHeaderField.innerRandomStreamKey.rawValue, header.innerStreamKey)
        for binary in header.innerHeaderBinaryFields { field(KDBXContainer.InnerHeaderField.binary.rawValue, binary) }
        field(KDBXContainer.InnerHeaderField.endOfHeader.rawValue, Data())
        data.append(xml)
        return data
    }
    let compressed = try timed(.saveGzip, &samples) { try Gzip.compress(payload) }
    let transformedKey = try timed(.saveKDF, &samples) { try key.derive(header.kdfParameters) }
    var keys = KDBXContainer.MasterKeys(masterSeed: header.masterSeed, transformedKey: transformedKey)
    defer { keys.wipe() }
    let cipher = try KDBXOuterCipher.require(uuid: header.cipherID)
    let encrypted = try timed(.saveEncrypt, &samples) {
        try cipher.encrypt(data: compressed, key: keys.masterKey, iv: header.encryptionIV)
    }
    return timed(.saveHMAC, &samples) { () -> Data in
        typealias Field = KDBXContainer.HeaderField
        var outer = Data()
        func field(_ id: UInt8, _ value: Data) {
            outer.append(id)
            outer.appendLittleEndian(UInt32(value.count))
            outer.append(value)
        }
        outer.appendLittleEndian(KDBXContainer.signature1)
        outer.appendLittleEndian(KDBXContainer.signature2)
        outer.appendLittleEndian(header.formatVersion.minorVersion)
        outer.appendLittleEndian(header.formatVersion.majorVersion)
        field(Field.cipherID.rawValue, header.cipherID)
        field(Field.compressionFlags.rawValue, Data(littleEndian: header.compressionFlags))
        field(Field.masterSeed.rawValue, header.masterSeed)
        field(Field.encryptionIV.rawValue, header.encryptionIV)
        field(Field.kdfParameters.rawValue, header.kdfParameters.serialized())
        for unknown in header.unknownOuterHeaderFields { field(unknown.id, unknown.data) }
        field(Field.endOfHeader.rawValue, Data())
        var framed = outer
        framed.append(KDBXCrypto.sha256(outer))
        framed.append(keys.headerHMAC(for: outer))
        var blockIndex: UInt64 = 0
        var offset = 0
        while true {
            let size = min(1_048_576, encrypted.count - offset)
            let block = encrypted.subdata(in: offset..<(offset + size))
            framed.append(KDBXContainer.blockHMAC(blockIndex: blockIndex, block: block, baseKey: keys.hmacBaseKey))
            framed.appendLittleEndian(Int32(size))
            framed.append(block)
            if block.isEmpty { return framed }
            offset += size
            blockIndex += 1
        }
    }
}

struct BenchmarkError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
