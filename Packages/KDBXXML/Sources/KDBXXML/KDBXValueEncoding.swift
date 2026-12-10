import Foundation

extension UUID {
    /// The UUID as KDBX stores it: the 16 raw bytes, base64-encoded.
    public var kdbxBase64String: String {
        withKDBXBytes { Data($0).base64EncodedString() }
    }

    /// The 16 raw bytes `kdbxBase64String` encodes.
    func withKDBXBytes<Result>(_ body: (UnsafeRawBufferPointer) -> Result) -> Result {
        withUnsafeBytes(of: uuid, body)
    }

    static let kdbxNone = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Reads element text: base64 of exactly 16 bytes, surrounding whitespace
    /// allowed. The all-zero UUID is returned as is.
    init?(kdbxText text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed), data.count == 16 else { return nil }
        self = data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

extension Date {
    /// Seconds from Foundation's reference date (2001-01-01 UTC) to the KDBX
    /// epoch (0001-01-01 UTC, .NET `DateTime`): 730,485 days.
    private static let kdbxEpochOffset: TimeInterval = -63_113_904_000

    /// The date as KDBX 4 stores it: little-endian Int64 seconds since
    /// 0001-01-01 UTC, base64-encoded. Fractions are cut; out-of-range dates
    /// saturate.
    public var kdbxBase64String: String {
        withKDBXBytes { Data($0).base64EncodedString() }
    }

    /// The 8 little-endian bytes `kdbxBase64String` encodes.
    func withKDBXBytes<Result>(_ body: (UnsafeRawBufferPointer) -> Result) -> Result {
        withUnsafeBytes(of: kdbxSeconds.littleEndian, body)
    }

    /// Reads only the KDBX 4 binary form.
    public init?(kdbxBase64String string: String) {
        guard let data = Data(base64Encoded: string), data.count == 8 else { return nil }
        let seconds = data.withUnsafeBytes { $0.loadUnaligned(as: Int64.self).littleEndian }
        self.init(timeIntervalSinceReferenceDate: Self.kdbxEpochOffset + TimeInterval(seconds))
    }

    /// This date cut to the whole second `kdbxBase64String` keeps.
    public var kdbxStoredDate: Date {
        Date(timeIntervalSinceReferenceDate: Self.kdbxEpochOffset + TimeInterval(kdbxSeconds))
    }

    /// Reads element text in either form: KDBX 4 binary, or the ISO 8601 text
    /// of KDBX 3.1 and some KDBX 4 writers. Surrounding whitespace is allowed.
    init?(kdbxText text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Checked first by shape: base64 can contain the `T` and `-` of ISO text.
        if trimmed.count == 12, let date = Date(kdbxBase64String: trimmed) {
            self = date
            return
        }
        guard let date = Self.isoFractional.date(from: trimmed) ?? Self.isoWhole.date(from: trimmed) else {
            return nil
        }
        self = date
    }

    // Shared because creating a formatter costs far more than parsing. ISO8601DateFormatter is
    // documented thread-safe but not Sendable; these are never mutated after creation.
    nonisolated(unsafe) private static let isoWhole = ISO8601DateFormatter()
    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private var kdbxSeconds: Int64 {
        let interval = timeIntervalSinceReferenceDate - Self.kdbxEpochOffset
        if interval.isNaN {
            return 0
        } else if interval >= Double(Int64.max) {
            return .max
        } else if interval <= Double(Int64.min) {
            return .min
        }
        return Int64(interval)
    }
}

/// Base64 as `Data.base64EncodedString()` writes it (standard alphabet, `=`
/// padding, no line breaks), appended to a byte buffer without building a
/// string.
enum Base64 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

    static func append(_ bytes: UnsafeRawBufferPointer, to output: inout [UInt8]) {
        var index = 0
        while index + 3 <= bytes.count {
            let group = UInt32(bytes[index]) << 16 | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2])
            output.append(alphabet[Int(group >> 18)])
            output.append(alphabet[Int(group >> 12 & 63)])
            output.append(alphabet[Int(group >> 6 & 63)])
            output.append(alphabet[Int(group & 63)])
            index += 3
        }
        switch bytes.count - index {
        case 1:
            let group = UInt32(bytes[index]) << 16
            output.append(alphabet[Int(group >> 18)])
            output.append(alphabet[Int(group >> 12 & 63)])
            output.append(contentsOf: "==".utf8)
        case 2:
            let group = UInt32(bytes[index]) << 16 | UInt32(bytes[index + 1]) << 8
            output.append(alphabet[Int(group >> 18)])
            output.append(alphabet[Int(group >> 12 & 63)])
            output.append(alphabet[Int(group >> 6 & 63)])
            output.append(UInt8(ascii: "="))
        default:
            break
        }
    }
}

extension KDBXDocument.RecycleBin {
    /// The stored UUID.
    var uuid: UUID {
        switch self {
        case .unset: .kdbxNone
        case .group(let uuid): uuid
        }
    }
}

extension KDBXDocument.InheritableBool {
    /// `True`/`False`/`null`, case-insensitive, whitespace allowed.
    init?(xmlText: String) {
        switch xmlText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "null": self = .inherit
        case "true": self = .enabled
        case "false": self = .disabled
        default: return nil
        }
    }

    /// KeePass casing.
    var xmlText: String {
        switch self {
        case .inherit: "null"
        case .enabled: "True"
        case .disabled: "False"
        }
    }
}
