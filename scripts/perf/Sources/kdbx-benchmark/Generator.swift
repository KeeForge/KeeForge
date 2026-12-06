@testable import KDBXKit
import Foundation
import KDBXXML

/// One synthetic database: KeePassXC-shaped XML (tab-indented, every
/// `<Times>` child, AutoType, history), sealed by KeeForge's container writer.
struct DatabaseSpec: Sendable {
    var entries: Int
    var historyFraction = 0.3
    var historyDepth = 5
    var attachments = 0
    var attachmentBytes = 500 * 1024

    var id: String { attachments > 0 ? "\(entries)+att" : "\(entries)" }
    var label: String {
        "\(entries.formatted()) entries" + (attachments > 0 ? " + \(attachments)x\(attachmentBytes / 1024) KB att." : "")
    }

    static let all: [DatabaseSpec] = [
        DatabaseSpec(entries: 500),
        DatabaseSpec(entries: 2_000),
        DatabaseSpec(entries: 10_000),
        DatabaseSpec(entries: 2_000, attachments: 20),
    ]
}

struct GeneratedDatabase {
    let spec: DatabaseSpec
    let file: Data
    let xmlBytes: Int
    let historyItems: Int
}

/// Deterministic, so every run and machine benchmarks the same bytes.
private struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

private let alphanumerics = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
private let words = ["account", "login", "backup", "server", "shared", "family", "bank", "mail", "cloud", "router",
                     "admin", "test", "work", "personal", "store", "shop", "game", "forum", "vpn", "wifi"]

enum Generator {
    static func generate(_ spec: DatabaseSpec, cipher: KDBXOuterCipher, kdfParameters: KDBXVariantMap,
                         key: BenchmarkKey) throws -> GeneratedDatabase {
        let binaries = (0..<spec.attachments).map { Data([0x01]) + randomBinary(spec.attachmentBytes, seed: UInt64($0) + 1000) }
        let header = try KDBXContainerWriter.prepareHeader(
            .fresh(.init(cipher: cipher, kdfParameters: kdfParameters, innerHeaderBinaryFields: binaries)),
            requiredMinorVersion: 0
        )
        var stream = try KDBXInnerStream(streamID: header.innerStreamID, key: header.innerStreamKey)
        let generated = xml(spec, stream: &stream)
        let file = try KDBXContainerWriter.seal(xml: generated.xml, header: header) { parameters in
            try key.derive(parameters)
        }
        return GeneratedDatabase(spec: spec, file: file, xmlBytes: generated.xml.count, historyItems: generated.historyItems)
    }

    private static func xml(_ spec: DatabaseSpec, stream: inout KDBXInnerStream) -> (xml: Data, historyItems: Int) {
        var rng = SplitMix(state: 42)
        var historyItems = 0
        var attachmentIndex = 0
        let date = Date(timeIntervalSince1970: 1_780_000_000).kdbxBase64String
        var x = ""
        x.reserveCapacity(spec.entries * 3_500)

        func line(_ depth: Int, _ s: String) {
            x += String(repeating: "\t", count: depth)
            x += s
            x += "\n"
        }
        func uuid() -> String {
            Data((0..<16).map { _ in UInt8(truncatingIfNeeded: rng.next()) }).base64EncodedString()
        }
        func randomString(_ n: Int) -> String {
            String((0..<n).map { _ in alphanumerics[rng.int(alphanumerics.count)] })
        }
        func sentence(_ n: Int) -> String {
            (0..<n).map { _ in words[rng.int(words.count)] }.joined(separator: " ")
        }
        func times(_ d: Int) {
            line(d, "<Times>")
            for name in ["LastModificationTime", "CreationTime", "LastAccessTime", "ExpiryTime"] {
                line(d + 1, "<\(name)>\(date)</\(name)>")
            }
            line(d + 1, "<Expires>False</Expires>")
            line(d + 1, "<UsageCount>0</UsageCount>")
            line(d + 1, "<LocationChanged>\(date)</LocationChanged>")
            line(d, "</Times>")
        }
        func string(_ d: Int, _ key: String, _ value: String, protected: Bool = false) {
            line(d, "<String>")
            line(d + 1, "<Key>\(key)</Key>")
            if protected {
                line(d + 1, "<Value Protected=\"True\">\(stream.apply(Data(value.utf8)).base64EncodedString())</Value>")
            } else if value.isEmpty {
                line(d + 1, "<Value/>")
            } else {
                line(d + 1, "<Value>\(value)</Value>")
            }
            line(d, "</String>")
        }
        func entry(_ d: Int, index: Int, version: Int, withHistory: Bool) {
            line(d, "<Entry>")
            line(d + 1, "<UUID>\(uuid())</UUID>")
            line(d + 1, "<IconID>0</IconID>")
            line(d + 1, "<ForegroundColor/>")
            line(d + 1, "<BackgroundColor/>")
            line(d + 1, "<OverrideURL/>")
            line(d + 1, "<Tags/>")
            times(d + 1)
            string(d + 1, "Notes", sentence(rng.int(24)))
            string(d + 1, "Password", randomString(20), protected: true)
            string(d + 1, "Recovery Code", randomString(32), protected: true)
            string(d + 1, "Title", "Service \(index) \(words[index % words.count])")
            string(d + 1, "URL", "https://www.service\(index).example.com/login")
            string(d + 1, "UserName", "user\(index)@example.com")
            if version == 0, attachmentIndex < spec.attachments {
                line(d + 1, "<Binary>")
                line(d + 2, "<Key>file\(attachmentIndex).bin</Key>")
                line(d + 2, "<Value Ref=\"\(attachmentIndex)\"/>")
                line(d + 1, "</Binary>")
                attachmentIndex += 1
            }
            line(d + 1, "<AutoType>")
            line(d + 2, "<Enabled>True</Enabled>")
            line(d + 2, "<DataTransferObfuscation>0</DataTransferObfuscation>")
            line(d + 1, "</AutoType>")
            if withHistory {
                line(d + 1, "<History>")
                for v in 1...spec.historyDepth {
                    entry(d + 2, index: index, version: v, withHistory: false)
                }
                historyItems += spec.historyDepth
                line(d + 1, "</History>")
            } else if version == 0 {
                line(d + 1, "<History/>")
            }
            line(d, "</Entry>")
        }
        func groupOpen(_ d: Int, _ name: String) {
            line(d, "<Group>")
            line(d + 1, "<UUID>\(uuid())</UUID>")
            line(d + 1, "<Name>\(name)</Name>")
            line(d + 1, "<Notes/>")
            line(d + 1, "<IconID>48</IconID>")
            times(d + 1)
            line(d + 1, "<IsExpanded>True</IsExpanded>")
            line(d + 1, "<DefaultAutoTypeSequence/>")
            line(d + 1, "<EnableAutoType>null</EnableAutoType>")
            line(d + 1, "<EnableSearching>null</EnableSearching>")
            line(d + 1, "<LastTopVisibleEntry>AAAAAAAAAAAAAAAAAAAAAA==</LastTopVisibleEntry>")
        }

        x += "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<KeePassFile>\n"
        line(1, "<Meta>")
        line(2, "<Generator>KeePassXC</Generator>")
        line(2, "<DatabaseName>Benchmark</DatabaseName>")
        line(2, "<DatabaseNameChanged>\(date)</DatabaseNameChanged>")
        line(2, "<MaintenanceHistoryDays>365</MaintenanceHistoryDays>")
        line(2, "<MemoryProtection>")
        line(3, "<ProtectTitle>False</ProtectTitle>")
        line(3, "<ProtectUserName>False</ProtectUserName>")
        line(3, "<ProtectPassword>True</ProtectPassword>")
        line(3, "<ProtectURL>False</ProtectURL>")
        line(3, "<ProtectNotes>False</ProtectNotes>")
        line(2, "</MemoryProtection>")
        line(2, "<CustomIcons/>")
        line(2, "<RecycleBinEnabled>True</RecycleBinEnabled>")
        line(2, "<RecycleBinUUID>AAAAAAAAAAAAAAAAAAAAAA==</RecycleBinUUID>")
        line(2, "<HistoryMaxItems>10</HistoryMaxItems>")
        line(2, "<HistoryMaxSize>6291456</HistoryMaxSize>")
        line(1, "</Meta>")
        line(1, "<Root>")
        groupOpen(2, "Root")
        let perGroup = 50
        var index = 0
        for g in 0..<max(1, (spec.entries + perGroup - 1) / perGroup) {
            groupOpen(3, "Group \(g)")
            for _ in 0..<perGroup where index < spec.entries {
                entry(4, index: index, version: 0, withHistory: Double(rng.int(1000)) / 1000 < spec.historyFraction)
                index += 1
            }
            line(3, "</Group>")
        }
        line(2, "</Group>")
        line(2, "<DeletedObjects/>")
        line(1, "</Root>")
        x += "</KeePassFile>\n"
        return (Data(x.utf8), historyItems)
    }

    private static func randomBinary(_ count: Int, seed: UInt64) -> Data {
        var rng = SplitMix(state: seed)
        var bytes = [UInt8](repeating: 0, count: count)
        var i = 0
        while i < count {
            var v = rng.next()
            for _ in 0..<8 where i < count {
                bytes[i] = UInt8(truncatingIfNeeded: v)
                v >>= 8
                i += 1
            }
        }
        return Data(bytes)
    }
}
