import Foundation
import XCTest
@testable import KDBXXML

final class ValueEncodingTests: XCTestCase {
    // Seconds from 0001-01-01 (.NET DateTime ticks / 10^7), checked with
    // Python's datetime: 2001-01-01 is 63113904000 (0x0EB1E1BF80) and
    // 1970-01-01 is 62135596800.
    func test_date_knownAnswersAgainstTheDotNetEpoch() throws {
        XCTAssertEqual(Date(timeIntervalSinceReferenceDate: 0).kdbxBase64String,
                       Data([0x80, 0xBF, 0xE1, 0xB1, 0x0E, 0x00, 0x00, 0x00]).base64EncodedString())
        XCTAssertEqual(Date(timeIntervalSince1970: 0).kdbxBase64String, "APeRdw4AAAA=", "62135596800 s")
        XCTAssertEqual(Date(kdbxBase64String: "APeRdw4AAAA="), Date(timeIntervalSince1970: 0))
        // KeePassXC wrote this LastModificationTime in keepassxc-recycled: 2026-11-04 05:43:04 UTC.
        XCTAssertEqual(Date(kdbxBase64String: "6Lx84g4AAAA="), ISO8601DateFormatter().date(from: "2026-11-04T05:43:04Z"))
    }

    func test_date_cutsFractionsAndSaturates() {
        let fractional = Date(timeIntervalSince1970: 10.9)
        XCTAssertEqual(fractional.kdbxStoredDate, Date(timeIntervalSince1970: 10))
        XCTAssertEqual(Date(kdbxBase64String: fractional.kdbxBase64String), Date(timeIntervalSince1970: 10))

        // 2031-06-15T08:30:00Z is 64 074 875 400 s after 0001-01-01 UTC.
        let futureDate = Date(timeIntervalSince1970: 1_939_278_600.75)
        var expectedSeconds = Int64(64_074_875_400).littleEndian
        let expectedFuture = withUnsafeBytes(of: &expectedSeconds) { Data($0).base64EncodedString() }
        XCTAssertEqual(futureDate.kdbxBase64String, expectedFuture)
        XCTAssertEqual(futureDate.kdbxStoredDate, Date(timeIntervalSince1970: 1_939_278_600))
        XCTAssertEqual(futureDate.kdbxStoredDate.kdbxBase64String, expectedFuture)

        let max = Data(repeating: 0xFF, count: 7) + Data([0x7F])
        let min = Data(repeating: 0, count: 7) + Data([0x80])
        XCTAssertEqual(Date.distantFuture.addingTimeInterval(1e20).kdbxBase64String, max.base64EncodedString())
        XCTAssertEqual(Date.distantPast.addingTimeInterval(-1e20).kdbxBase64String, min.base64EncodedString())
        XCTAssertEqual(Date(timeIntervalSinceReferenceDate: .nan).kdbxBase64String, Data(count: 8).base64EncodedString())
    }

    func test_date_extremesReadBackAndWriteExactly() throws {
        for seconds in [Int64.max, Int64.min, 0] {
            var littleEndian = seconds.littleEndian
            let text = withUnsafeBytes(of: &littleEndian) { Data($0) }.base64EncodedString()
            XCTAssertEqual(try XCTUnwrap(Date(kdbxBase64String: text)).kdbxBase64String, text, "\(seconds)")
        }
    }

    func test_date_readsEitherFormAndRejectsTheRest() {
        XCTAssertEqual(Date(kdbxText: " APeRdw4AAAA=\n"), Date(timeIntervalSince1970: 0))
        XCTAssertEqual(Date(kdbxText: "1970-01-01T00:00:00Z"), Date(timeIntervalSince1970: 0))
        XCTAssertEqual(Date(kdbxText: "1970-01-01T00:00:00.500Z"), Date(timeIntervalSince1970: 0.5))
        // A 12-character binary form with T and - in it is still binary.
        let tricky = Data([0x4D, 0x2D, 0x54, 0x00, 0x00, 0x00, 0x00, 0x00]).base64EncodedString()
        XCTAssertNotNil(Date(kdbxText: tricky))
        XCTAssertNil(Date(kdbxText: "yesterday"))
        XCTAssertNil(Date(kdbxText: "AAAA"))
        XCTAssertNil(Date(kdbxBase64String: "AAAAAAAAAAAAAAAA"), "12 bytes, not 8")
    }

    func test_date_isoTextKnownAnswers() {
        let epoch = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(Date(kdbxText: "1970-01-01T02:00:00+02:00"), epoch)
        XCTAssertEqual(Date(kdbxText: "1969-12-31T19:00:00-05:00"), epoch)
        XCTAssertEqual(Date(kdbxText: "1970-01-01T00:00:00.000Z"), epoch)
        XCTAssertEqual(Date(kdbxText: "1970-01-01T05:30:00.250+05:30"), Date(timeIntervalSince1970: 0.25))
        XCTAssertEqual(Date(kdbxText: "\t2020-09-13T12:26:40Z "), Date(timeIntervalSince1970: 1_600_000_000))
        for garbage in ["", " ", "False", "0", "True", "1970-01-01", "1970-01-01T00:00:00", "1970-13-01T00:00:00Z",
                        "1970-01-01 00:00:00Z", "1970-01-01T00:00:00.Z", "APeRdw4AAAA", "APeRdw4AAAA=="] {
            XCTAssertNil(Date(kdbxText: garbage), garbage)
        }
    }

    /// The shared formatters accept and reject exactly what a fresh pair does, from any thread.
    func test_date_isoTextMatchesFreshFormattersConcurrently() {
        let corpus = ["1970-01-01T00:00:00Z", "2026-11-04T05:43:04.123Z", "2026-11-04T05:43:04+09:00",
                      "2026-11-04T05:43:04.5-03:30", "2026-11-04T05:43:04", "2026-11-04", "2026-11-04T05:43Z",
                      "20261104T054304Z", "2026-02-30T00:00:00Z", "9999-12-31T23:59:59Z", "0001-01-01T00:00:00Z",
                      "2026-11-04t05:43:04z", "yesterday", "False", "0"]
        func fresh(_ text: String) -> Date? {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        let expected = corpus.map(fresh)
        let mismatches = LockedStrings()
        DispatchQueue.concurrentPerform(iterations: 64) { round in
            for (index, text) in corpus.enumerated() where Date(kdbxText: text) != expected[index] {
                mismatches.add("\(round): \(text)")
            }
        }
        XCTAssertEqual(mismatches.values, [])
    }

    func test_uuid_knownAnswerAndReading() {
        let uuid = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
        XCTAssertEqual(uuid.kdbxBase64String, "ABEiM0RVZneImaq7zN3u/w==")
        XCTAssertEqual(UUID(kdbxText: "\tABEiM0RVZneImaq7zN3u/w== "), uuid)
        XCTAssertEqual(UUID(kdbxText: "AAAAAAAAAAAAAAAAAAAAAA=="), .kdbxNone)
        XCTAssertNil(UUID(kdbxText: "ABEiM0RVZneImaq7zN3u"))
        XCTAssertNil(UUID(kdbxText: "not base64"))
    }

    func test_base64_matchesFoundation() {
        var bytes: [UInt8] = []
        for length in 0...40 {
            var output: [UInt8] = []
            bytes.withUnsafeBytes { Base64.append($0, to: &output) }
            XCTAssertEqual(String(decoding: output, as: UTF8.self), Data(bytes).base64EncodedString(), "\(length)")
            bytes.append(UInt8(truncatingIfNeeded: length &* 97 &+ 251))
        }
        let all = [UInt8](0...255)
        var output: [UInt8] = []
        all.withUnsafeBytes { Base64.append($0, to: &output) }
        XCTAssertEqual(String(decoding: output, as: UTF8.self), Data(all).base64EncodedString())
    }

    func test_inheritableBool_xmlText() {
        XCTAssertEqual(KDBXDocument.InheritableBool.allCases.map(\.xmlText), ["null", "True", "False"])
        for value in KDBXDocument.InheritableBool.allCases {
            XCTAssertEqual(KDBXDocument.InheritableBool(xmlText: value.xmlText), value)
        }
        XCTAssertNil(KDBXDocument.InheritableBool(xmlText: "yes"))
    }

    func test_xmlText_combiningMarksDoNotHideCharactersFromEscaping() {
        // A combining mark joins the character before it into one grapheme,
        // which hid `<` and `&` from a `replacingOccurrences` search.
        let text = "a<\u{338}b &\u{301} >\u{338} x\r\ny"
        let escaped = XMLText.escape(text)
        XCTAssertEqual(escaped, "a&lt;\u{338}b &amp;\u{301} &gt;\u{338} x&#xD;\ny")
        XCTAssertEqual(XMLText.unescape(escaped), text)
        XCTAssertEqual(XMLText.unescape(XMLText.escapeAttribute("\"\u{301}'\u{301}")), "\"\u{301}'\u{301}")
    }

    func test_xmlText_escapingRoundTrips() {
        let text = "a & b < c > d \" e ' f \r g"
        XCTAssertEqual(XMLText.escape(text), "a &amp; b &lt; c &gt; d \" e ' f &#xD; g")
        XCTAssertEqual(XMLText.unescape(XMLText.escapeAttribute(text)), text)
        XCTAssertEqual(XMLText.unescape("&amp;lt;"), "&lt;", "&amp; is resolved last")
        XCTAssertEqual(XMLText.escapeAttribute(text), "a &amp; b &lt; c &gt; d &quot; e &apos; f &#xD; g")
        XCTAssertEqual(XMLText.unescape("&lt;&gt;&quot;&apos;&#xD;&amp;"), "<>\"'\r&")
        XCTAssertEqual(XMLText.unescape("&unknown; & &amp"), "&unknown; & &amp", "other ampersands are kept")
        XCTAssertEqual(XMLText.unescape("plain"), "plain")
        XCTAssertEqual(XMLText.escape("plain é"), "plain é")
        XCTAssertEqual(XMLText.escape(""), "")
        XCTAssertEqual(XMLText.splitTags(" a ,b;; c\n"), ["a", "b", "c"])
        XCTAssertEqual(XMLText.splitTags("a\n,b"), ["a\n", "b"], "pieces trim spaces, not newlines")
    }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ value: String) { lock.withLock { storage.append(value) } }
    var values: [String] { lock.withLock { storage } }
}
