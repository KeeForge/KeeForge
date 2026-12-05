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

    /// XML 1.0 `Char`.
    static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
        default: false
        }
    }

    static func firstInvalidScalar(in text: String) -> Unicode.Scalar? {
        text.unicodeScalars.first { !isAllowed($0) }
    }

    /// `xml` with the content of every protected value replaced, in order.
    /// Canonical fragments escape `<` and `>` in text and attributes, so the
    /// next `>` ends a tag and the next `</Value>` ends its value.
    static func replacingProtectedValues(in xml: String, _ transform: (Substring) -> String) -> String {
        var output = ""
        var rest = Substring(xml)
        while let open = rest.range(of: "<Value"),
              let close = rest[open.upperBound...].firstIndex(of: ">"),
              let end = rest[close...].range(of: "</Value>") {
            let tag = rest[open.lowerBound...close]
            let content = rest.index(after: close)..<end.lowerBound
            guard isProtectedValueTag(tag) else {
                output += rest[..<content.lowerBound]
                rest = rest[content.lowerBound...]
                continue
            }
            output += rest[..<content.lowerBound] + transform(rest[content])
            rest = rest[content.upperBound...]
        }
        return output + rest
    }

    /// `<Value …>` (not `<ValueX>` or self-closing) whose `Protected` attribute
    /// is `true` in any case.
    private static func isProtectedValueTag(_ tag: Substring) -> Bool {
        let afterName = tag.dropFirst("<Value".count)
        guard let next = afterName.first, next == " " || next == ">", !tag.hasSuffix("/>"),
              let attribute = afterName.range(of: " Protected=\"") else { return false }
        return afterName[attribute.upperBound...].prefix { $0 != "\"" }.lowercased() == "true"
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
        var depth = 0
        var deepest = 0
        for (byte, next) in zip(xml.utf8, xml.utf8.dropFirst()) where byte == UInt8(ascii: "<") {
            if next == UInt8(ascii: "/") {
                depth -= 1
            } else {
                depth += 1
                deepest = max(deepest, depth)
            }
        }
        return deepest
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
