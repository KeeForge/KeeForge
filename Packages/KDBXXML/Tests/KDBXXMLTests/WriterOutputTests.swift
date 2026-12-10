import CryptoKit
import Foundation
import KDBXKit
import XCTest
@testable import KDBXXML

/// The writer's exact bytes for a large KeePassXC-shaped document and the
/// fixtures, pinned by digest. The digests were recorded from the writer
/// before it wrote into one byte buffer, so any change to the output, however
/// small, fails here.
final class WriterOutputTests: XCTestCase {
    func test_largeSyntheticDocument_matchesTheRecordedOutput() throws {
        let document = try read(SyntheticPayload.xml(entries: 400))
        let data = try document.serialized(innerStream: .chaCha20, innerStreamKey: TestStream.key)
        XCTAssertEqual(digest(data), "7cfa0b70054f1be8b38f4758699e892c694ee24f2502368aceef4940c5c7f5ad")
    }

    func test_fixtures_matchTheRecordedOutput() throws {
        let expected = [
            "keepassxc-recycled": "69417b3d05a4e8be195526b849ad53b8924a20708006308b66905d12ff53cadd",
            "kitchen-sink": "1f083eba62f29b69264f3ddc182bb1a5d024b978dd03de764603291d28ef6dd1",
            "legacy-kdbx31": "7a2a90c8ac3af48534175817cabee38304bea8a0046924c73face6d790846c7f",
        ]
        for (name, digest) in expected {
            let document = try Fixture.payload(name).read()
            let data = try document.serialized(innerStream: .chaCha20, innerStreamKey: TestStream.key)
            XCTAssertEqual(self.digest(data), digest, name)
        }
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Deterministic payload XML shaped like a KeePassXC database, with the
/// text the writer escapes, protected values in typed fields and fragments,
/// attachments, history, and elements the document does not model.
enum SyntheticPayload {
    static func xml(entries count: Int) -> String {
        var masks = MaskSequence()
        var xml = "<KeePassFile><Lead a=\"1\" b=\"&quot;q&quot;\"><Value Protected=\"True\">\(masks.next("lead"))</Value></Lead>"
        xml += """
        <Meta><Generator>KeePassXC</Generator><DatabaseName>Vault &amp; co</DatabaseName>\
        <DatabaseNameChanged>\(date(0))</DatabaseNameChanged><MaintenanceHistoryDays>365</MaintenanceHistoryDays>\
        <Color></Color><MasterKeyChanged>\(date(1))</MasterKeyChanged><MasterKeyChangeRec>-1</MasterKeyChangeRec>\
        <MemoryProtection><ProtectTitle>False</ProtectTitle><ProtectPassword>True</ProtectPassword></MemoryProtection>\
        <CustomIcons><Icon><UUID>\(uuid(9_999))</UUID><Data>iVBORw0KGgo=</Data></Icon></CustomIcons>\
        <RecycleBinEnabled>True</RecycleBinEnabled><RecycleBinUUID>\(uuid(9_998))</RecycleBinUUID>\
        <HistoryMaxItems>10</HistoryMaxItems><HistoryMaxSize>6291456</HistoryMaxSize>\
        <Binaries><Binary ID="0" Compressed="True">H4sIAAAAAAAA</Binary></Binaries>\
        <CustomData><Item><Key>KPXC_DECRYPTION_TIME_PREFERENCE</Key><Value>100</Value></Item></CustomData></Meta>
        """
        xml += "<Mid></Mid><Root><Group>\(groupHead(0, name: "Root"))"
        var index = 0
        for groupNumber in 1...4 {
            xml += "<Group>\(groupHead(groupNumber, name: "Group \(groupNumber) <&>"))"
            for _ in 0..<count / 4 {
                xml += entry(index, masks: &masks, withHistory: index % 3 == 0)
                index += 1
            }
            xml += "<Group>\(groupHead(100 + groupNumber, name: "Nested é\u{301}"))</Group></Group>"
        }
        xml += "</Group><DeletedObjects>"
        for number in 0..<20 {
            xml += "<DeletedObject><UUID>\(uuid(50_000 + number))</UUID><DeletionTime>\(date(number))</DeletionTime></DeletedObject>"
        }
        xml += "</DeletedObjects></Root><Tail><Value Protected=\"True\">\(masks.next("tail"))</Value></Tail></KeePassFile>"
        return xml
    }

    private static func groupHead(_ number: Int, name: String) -> String {
        let escaped = XMLText.escape(name)
        return """
        <UUID>\(uuid(10_000 + number))</UUID><Name>\(escaped)</Name><Notes>Notes for \(escaped)&#xD;
        line</Notes><IconID>\(number % 69)</IconID>\(times(number))<IsExpanded>\(number.isMultiple(of: 2) ? "True" : "False")</IsExpanded>\
        <DefaultAutoTypeSequence></DefaultAutoTypeSequence><EnableAutoType>null</EnableAutoType>\
        <EnableSearching>\(number.isMultiple(of: 2) ? "null" : "False")</EnableSearching>\
        <LastTopVisibleEntry>AAAAAAAAAAAAAAAAAAAAAA==</LastTopVisibleEntry>\
        <PreviousParentGroup>\(uuid(10_000))</PreviousParentGroup><Tags>g\(number);team</Tags>\
        <CustomData><Item><Key>k</Key><Value>v\(number)</Value></Item></CustomData>
        """
    }

    private static func entry(_ number: Int, masks: inout MaskSequence, withHistory: Bool) -> String {
        var xml = "<Entry>" + entryBody(number, masks: &masks)
        if withHistory {
            xml += "<History>"
            for version in 0..<5 {
                xml += "<Entry>" + entryBody(number, version: version, masks: &masks) + "</Entry>"
            }
            xml += "</History>"
        }
        return xml + "</Entry>"
    }

    private static func entryBody(_ number: Int, version: Int = -1, masks: inout MaskSequence) -> String {
        let suffix = version < 0 ? "" : " v\(version)"
        var xml = """
        <UUID>\(uuid(number))</UUID><IconID>\(number % 69)</IconID><ForegroundColor></ForegroundColor>\
        <BackgroundColor>#FF0000</BackgroundColor><OverrideURL></OverrideURL>\
        <Tags>\(number.isMultiple(of: 5) ? "work,ünï" : "")</Tags>\(times(number + version))
        """
        let fields: [(String, String, Bool)] = [
            ("Title", "Entry \(number)\(suffix) & <title>", false),
            ("UserName", "user\(number)@example.com", false),
            ("Password", "p@ss\"\(number)'<>&\u{301}\(suffix)", true),
            ("URL", "https://example.com/\(number)?a=1&b=2", false),
            ("Notes", "Line one\r\nLine two 日本語 🙂 \(number)\(suffix)", false),
            ("otp", "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&n=\(number)", true),
            ("Custom &amp;", "", number.isMultiple(of: 7)),
        ]
        for (key, value, isProtected) in fields {
            let text = isProtected ? masks.next(value) : XMLText.escape(value)
            xml += "<String><Key>\(XMLText.escape(key))</Key><Value\(isProtected ? " Protected=\"True\"" : "")>\(text)</Value></String>"
            if key == "UserName", number.isMultiple(of: 4) {
                xml += "<Binary><Key>early \(number).txt</Key><Value Ref=\"\(number % 3)\"/></Binary>"
            }
        }
        if number.isMultiple(of: 6) {
            xml += "<Binary><Key>file &amp; \(number).bin</Key><Value Ref=\"\(number % 5)\"/></Binary>"
        }
        xml += """
        <AutoType><Enabled>True</Enabled><DataTransferObfuscation>0</DataTransferObfuscation>\
        <Association><Window>Win \(number)</Window><KeystrokeSequence>{USERNAME}{TAB}</KeystrokeSequence></Association></AutoType>
        """
        if number.isMultiple(of: 8) {
            xml += "<Vendor kind=\"x\"><Value Protected=\"True\">\(masks.next("vendor \(number) <&>"))</Value><Value>plain</Value></Vendor>"
        }
        return xml
    }

    private static func times(_ number: Int) -> String {
        """
        <Times><CreationTime>\(date(number))</CreationTime><LastModificationTime>\(date(number + 1))</LastModificationTime>\
        <LastAccessTime>\(date(number + 2))</LastAccessTime><ExpiryTime>\(date(number + 3))</ExpiryTime>\
        <Expires>False</Expires><UsageCount>\(number)</UsageCount><LocationChanged>\(date(number + 4))</LocationChanged></Times>
        """
    }

    private static func uuid(_ number: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: UInt64(number).bigEndian) { bytes.replaceSubrange(8..<16, with: $0) }
        bytes[0] = 0x4B
        return Data(bytes).base64EncodedString()
    }

    private static func date(_ number: Int) -> String {
        Date(unix: 1_600_000_000 + number * 86_400).kdbxBase64String
    }

    /// The test stream applied in document order, as a writer would.
    private struct MaskSequence {
        var stream = TestStream.make()

        mutating func next(_ plaintext: String) -> String {
            stream.apply(Data(plaintext.utf8)).base64EncodedString()
        }
    }
}
