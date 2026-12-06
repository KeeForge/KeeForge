import Foundation

enum XMLText {
    /// Escapes text content. A literal CR would read back as LF, so it becomes
    /// a character reference.
    static func escape(_ text: String) -> String {
        escaped(text, quotes: false)
    }

    static func escapeAttribute(_ text: String) -> String {
        escaped(text, quotes: true)
    }

    /// One pass over the UTF-8 bytes: a combining mark after `&`, `<`, or `>`
    /// hides it from a search by `Character`, but not from this.
    /// Text with nothing to escape is returned as is.
    private static func escaped(_ text: String, quotes: Bool) -> String {
        var source = text
        return source.withUTF8 { bytes -> String? in
            var extra = 0
            for byte in bytes {
                extra += entity(for: byte, quotes: quotes).map { $0.utf8CodeUnitCount - 1 } ?? 0
            }
            guard extra > 0 else { return nil }
            return String(unsafeUninitializedCapacity: bytes.count + extra) { output in
                var count = 0
                for byte in bytes {
                    if let entity = entity(for: byte, quotes: quotes) {
                        entity.withUTF8Buffer { entityBytes in
                            for entityByte in entityBytes {
                                output[count] = entityByte
                                count += 1
                            }
                        }
                    } else {
                        output[count] = byte
                        count += 1
                    }
                }
                return count
            }
        } ?? text
    }

    private static func entity(for byte: UInt8, quotes: Bool) -> StaticString? {
        switch byte {
        case UInt8(ascii: "&"): "&amp;"
        case UInt8(ascii: "<"): "&lt;"
        case UInt8(ascii: ">"): "&gt;"
        case UInt8(ascii: "\r"): "&#xD;"
        case UInt8(ascii: "\"") where quotes: "&quot;"
        case UInt8(ascii: "'") where quotes: "&apos;"
        default: nil
        }
    }

    /// Reverses `escape` and `escapeAttribute`, the only forms canonical
    /// fragments contain, in one left-to-right pass over the UTF-8 bytes. Any
    /// other `&` is kept as is.
    static func unescape(_ text: String) -> String {
        var source = text
        return source.withUTF8 { bytes -> String? in
            guard bytes.contains(UInt8(ascii: "&")) else { return nil }
            return String(unsafeUninitializedCapacity: bytes.count) { output in
                var count = 0
                var index = 0
                while index < bytes.count {
                    if bytes[index] == UInt8(ascii: "&"),
                       let (character, length) = decodedEntity(in: bytes, at: index) {
                        output[count] = character
                        index += length
                    } else {
                        output[count] = bytes[index]
                        index += 1
                    }
                    count += 1
                }
                return count
            }
        } ?? text
    }

    private static let entities: [(bytes: [UInt8], character: UInt8)] = [
        (Array("&amp;".utf8), UInt8(ascii: "&")),
        (Array("&lt;".utf8), UInt8(ascii: "<")),
        (Array("&gt;".utf8), UInt8(ascii: ">")),
        (Array("&quot;".utf8), UInt8(ascii: "\"")),
        (Array("&apos;".utf8), UInt8(ascii: "'")),
        (Array("&#xD;".utf8), UInt8(ascii: "\r")),
    ]

    private static func decodedEntity(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> (UInt8, Int)? {
        let rest = bytes[index...]
        for entity in entities where rest.starts(with: entity.bytes) {
            return (entity.character, entity.bytes.count)
        }
        return nil
    }

    static func firstInvalidScalar(in text: String) -> Unicode.Scalar? {
        var text = text
        return text.withUTF8(firstInvalidScalar(inUTF8:))
    }

    /// The first scalar of valid UTF-8 that XML 1.0 cannot carry, found byte
    /// by byte: valid UTF-8 has no surrogates and nothing past U+10FFFF, so
    /// only C0 controls other than tab, LF, and CR, and U+FFFE and U+FFFF
    /// (`EF BF BE`, `EF BF BF`) can fail.
    static func firstInvalidScalar(inUTF8 bytes: UnsafeBufferPointer<UInt8>) -> Unicode.Scalar? {
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte < 0x20, byte != 0x09, byte != 0x0A, byte != 0x0D {
                return Unicode.Scalar(byte)
            }
            if byte == 0xEF, index + 2 < bytes.count, bytes[index + 1] == 0xBF, bytes[index + 2] >= 0xBE {
                return Unicode.Scalar(0xFFFE + UInt32(bytes[index + 2] - 0xBE))
            }
            index += 1
        }
        return nil
    }

    /// The first scalar XML 1.0 cannot carry in a canonical fragment as the
    /// writer emits it: protected values are base64 on disk, so they are
    /// skipped.
    static func firstInvalidScalar(outsideProtectedValuesIn xml: String) -> Unicode.Scalar? {
        var xml = xml
        return xml.withUTF8 { bytes in
            var found: Unicode.Scalar?
            scanProtectedValues(in: bytes) { range in
                found = found ?? firstInvalidScalar(inUTF8: UnsafeBufferPointer(rebasing: bytes[range]))
            } protected: { _ in }
            return found
        }
    }

    /// Appends `text` escaped as `escape` does, without building a string.
    static func appendEscaped(_ text: String, to output: inout [UInt8]) {
        var text = text
        text.withUTF8 { bytes in
            var start = 0
            for index in 0..<bytes.count {
                guard let entity = entity(for: bytes[index], quotes: false) else { continue }
                output.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[start..<index]))
                entity.withUTF8Buffer { output.append(contentsOf: $0) }
                start = index + 1
            }
            output.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[start...]))
        }
    }

    /// Walks a canonical fragment's UTF-8 in order, passing each run outside
    /// protected values to `plain` and each protected value's content to
    /// `protected`. Canonical fragments escape `<` and `>` in text and
    /// attributes, so the next `>` ends a tag and the next `</Value>` ends its
    /// value. Matching is by byte, so a combining mark after `>` cannot hide
    /// a tag's end. Every run starts and ends at an ASCII byte, so each is
    /// valid UTF-8 on its own.
    static func scanProtectedValues(
        in bytes: UnsafeBufferPointer<UInt8>,
        plain: (Range<Int>) -> Void,
        protected: (Range<Int>) -> Void
    ) {
        var plainStart = 0
        var searchStart = 0
        while let open = firstIndex(of: valueOpen, in: bytes, from: searchStart),
              let close = firstIndex(of: tagClose, in: bytes, from: open + valueOpen.count),
              let end = firstIndex(of: valueClose, in: bytes, from: close) {
            guard isProtectedValueTag(bytes, open: open, close: close) else {
                searchStart = close + 1
                continue
            }
            plain(plainStart..<close + 1)
            protected(close + 1..<end)
            plainStart = end
            searchStart = end
        }
        plain(plainStart..<bytes.count)
    }

    private static let tagClose = [UInt8(ascii: ">")]
    private static let valueOpen = Array("<Value".utf8)
    private static let valueClose = Array("</Value>".utf8)
    private static let protectedAttribute = Array(" Protected=\"".utf8)

    /// `<Value …>` (not `<ValueX>` or self-closing) whose `Protected` attribute
    /// is `true` in any case. `open` is the `<` and `close` the `>`.
    private static func isProtectedValueTag(_ bytes: UnsafeBufferPointer<UInt8>, open: Int, close: Int) -> Bool {
        let afterName = open + valueOpen.count
        let next = bytes[afterName]
        guard next == UInt8(ascii: " ") || next == UInt8(ascii: ">"), bytes[close - 1] != UInt8(ascii: "/"),
              let attribute = firstIndex(of: protectedAttribute, in: bytes, from: afterName, before: close) else {
            return false
        }
        let start = attribute + protectedAttribute.count
        var end = start
        while end <= close, bytes[end] != UInt8(ascii: "\"") {
            end += 1
        }
        // ASCII case folding is enough: only `T`, `R`, `U`, and `E` fold to
        // the letters of `true`, and no other byte ORed with 0x20 gives them.
        return end - start == 4 && zip(bytes[start..<end], "true".utf8).allSatisfy { $0 | 0x20 == $1 }
    }

    /// The first index at or after `start` where `pattern` begins, ending
    /// before `limit`.
    private static func firstIndex(
        of pattern: [UInt8],
        in bytes: UnsafeBufferPointer<UInt8>,
        from start: Int,
        before limit: Int? = nil
    ) -> Int? {
        let last = (limit ?? bytes.count) - pattern.count
        let first = pattern[0]
        var index = start
        while index <= last {
            if bytes[index] == first, pattern.indices.allSatisfy({ bytes[index + $0] == pattern[$0] }) {
                return index
            }
            index += 1
        }
        return nil
    }

    /// `<name attributes>content</name>`, attributes sorted by name.
    static func element(_ name: String, attributes: [String: String] = [:], content: String) -> String {
        var xml = "<" + name
        for (key, value) in attributes.sorted(by: { $0.key < $1.key }) {
            xml += " " + key + "=\"" + escapeAttribute(value) + "\""
        }
        xml += ">" + content + "</" + name + ">"
        return xml
    }

    /// How deeply a canonical fragment nests its elements: 1 for a leaf.
    /// Canonical fragments pair every tag and escape `<` in text and
    /// attributes, so each `<` opens or closes an element.
    static func elementDepth(of xml: String) -> Int {
        var xml = xml
        return xml.withUTF8 { bytes in
            var depth = 0
            var deepest = 0
            var index = 0
            while index + 1 < bytes.count {
                if bytes[index] == UInt8(ascii: "<") {
                    if bytes[index + 1] == UInt8(ascii: "/") {
                        depth -= 1
                    } else {
                        depth += 1
                        deepest = max(deepest, depth)
                    }
                }
                index += 1
            }
            return deepest
        }
    }

    /// KeePass splits stored tags on `,` and `;`, trims each, and drops
    /// empties. No dedupe, no reordering.
    static func splitTags(_ text: String) -> [String] {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet([",", ";"]))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
