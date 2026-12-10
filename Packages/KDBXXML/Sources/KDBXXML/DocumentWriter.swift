import Foundation
import KDBXKit

/// Writes a `KDBXDocument` as payload XML.
///
/// Each container emits its typed children in `ChildOrder` and, before
/// each one, the opaque fragments recorded at that count; fragments past the
/// last typed child trail before the closing tag. A typed child replaces any
/// direct opaque fragment of the same name in its container, so a document can
/// never carry two of an element KeePass expects once.
///
/// Output goes straight into one byte buffer: tags are static, text is
/// escaped and values base64-encoded as they are appended, so no element
/// builds a string of its own.
final class DocumentWriter {
    private var innerStream: KDBXInnerStream
    private var output: [UInt8] = []

    private static let prolog = [0xEF, 0xBB, 0xBF] +
        Array("<?xml version=\"1.0\" encoding=\"utf-8\" standalone=\"yes\"?>\n".utf8)

    init(innerStream: KDBXInnerStream) {
        self.innerStream = innerStream
    }

    func write(_ document: KDBXDocument) throws -> Data {
        try document.validateForWriting()
        output = Self.prolog
        var children = Fragments(document.unknownXML, path: [], typedNames: ["Meta", "Root"])
        append("<KeePassFile>")
        typed(&children) { meta(document.meta) }
        typed(&children) { root(document.root) }
        trailing(&children)
        append("</KeePassFile>")
        return Data(output)
    }

    // MARK: - Containers

    private func meta(_ meta: KDBXDocument.Meta) {
        container("Meta", meta.layout.children, meta.unknownXML, path: [])
    }

    private func root(_ root: KDBXDocument.Root) {
        var children = Fragments(
            root.unknownXML,
            path: [],
            typedNames: root.deletedObjects.isEmpty ? [] : ["DeletedObjects"]
        )
        append("<Root>")
        for entry in root.entries {
            typed(&children) { self.entry(entry) }
        }
        for group in root.groups {
            typed(&children) { self.group(group) }
        }
        if !root.deletedObjects.isEmpty {
            typed(&children) { deletedObjects(root.deletedObjects) }
        }
        trailing(&children)
        append("</Root>")
    }

    fileprivate func group(_ group: KDBXDocument.Group) {
        container("Group", group.layout.children, group.unknownXML, path: [])
    }

    fileprivate func entry(_ entry: KDBXDocument.Entry) {
        let typedChildren = entry.layout.children
        var children = Fragments(entry.unknownXML, path: [], typedNames: typedChildren.map(\.name))
        // Attachments are typed children too, but their recorded positions
        // count only the other typed children (`attachmentAnchor`).
        var attachmentAnchor = 0
        var pendingAttachments = entry.binaries
        append("<Entry>")
        for child in typedChildren {
            opaque(&children)
            for attachment in pendingAttachments where attachment.insertionIndex == attachmentAnchor {
                binary(attachment)
                children.knownChildCount += 1
                opaque(&children)
            }
            pendingAttachments.removeAll { $0.insertionIndex == attachmentAnchor }
            child.write(self)
            children.knownChildCount += 1
            attachmentAnchor += 1
        }
        // Positions at or past the last typed child, new attachments included.
        pendingAttachments.forEach(binary)
        trailing(&children)
        append("</Entry>")
    }

    fileprivate func history(_ entries: [KDBXDocument.Entry], _ unknownXML: OpaqueXMLNodes) {
        let children = entries.map { entry in TypedChild("Entry") { $0.entry(entry) } }
        container("History", children, unknownXML, path: ["History"])
    }

    fileprivate func times(_ times: KDBXDocument.Times, _ unknownXML: OpaqueXMLNodes) {
        container("Times", times.layout.children, unknownXML, path: ["Times"])
    }

    /// `<tag>` with its typed children, each after the fragments recorded
    /// before it, and the remaining fragments last.
    private func container(_ tag: StaticString, _ typedChildren: [TypedChild], _ unknownXML: OpaqueXMLNodes, path: [String]) {
        var children = Fragments(unknownXML, path: path, typedNames: typedChildren.map(\.name))
        append("<")
        append(tag)
        append(">")
        for child in typedChildren {
            typed(&children) { child.write(self) }
        }
        trailing(&children)
        append("</")
        append(tag)
        append(">")
    }

    // MARK: - Leaves

    private func deletedObjects(_ objects: [KDBXDocument.DeletedObject]) {
        append("<DeletedObjects>")
        for object in objects {
            append("<DeletedObject>")
            element("UUID", uuid: object.uuid)
            element("DeletionTime", date: object.deletionTime)
            append("</DeletedObject>")
        }
        append("</DeletedObjects>")
    }

    fileprivate func string(_ field: KDBXDocument.Field) {
        append("<String>")
        element("Key", text: field.key)
        if field.isProtected {
            append("<Value Protected=\"True\">")
            mask(field.value)
        } else {
            append("<Value>")
            XMLText.appendEscaped(field.value, to: &output)
        }
        append("</Value></String>")
    }

    private func binary(_ attachment: KDBXDocument.BinaryReference) {
        append("<Binary>")
        element("Key", text: attachment.key)
        append("<Value Ref=\"")
        append(String(attachment.ref))
        append("\"/></Binary>")
    }

    /// `<name>` and its escaped text.
    fileprivate func element(_ name: StaticString, text: String) {
        open(name)
        XMLText.appendEscaped(text, to: &output)
        close(name)
    }

    /// `<name>` and text that never needs escaping: numbers and keywords.
    fileprivate func element(_ name: StaticString, plain text: String) {
        open(name)
        append(text)
        close(name)
    }

    fileprivate func element(_ name: StaticString, uuid: UUID) {
        open(name)
        uuid.withKDBXBytes { Base64.append($0, to: &output) }
        close(name)
    }

    fileprivate func element(_ name: StaticString, date: Date) {
        open(name)
        date.withKDBXBytes { Base64.append($0, to: &output) }
        close(name)
    }

    private func open(_ name: StaticString) {
        append("<")
        append(name)
        append(">")
    }

    private func close(_ name: StaticString) {
        append("</")
        append(name)
        append(">")
    }

    private func append(_ text: StaticString) {
        text.withUTF8Buffer { output.append(contentsOf: $0) }
    }

    private func append(_ text: String) {
        var text = text
        text.withUTF8 { output.append(contentsOf: $0) }
    }

    /// The plaintext masked with the next bytes of the inner stream, base64.
    private func mask(_ plaintext: String) {
        let masked = innerStream.apply(Data(plaintext.utf8))
        masked.withUnsafeBytes { Base64.append($0, to: &output) }
    }

    // MARK: - Opaque fragments

    /// The opaque fragments one container writes, by position, and its
    /// running count of typed children.
    private struct Fragments {
        /// Sorted by position, recorded order kept within one.
        private let nodes: [OpaqueXMLNodes.Node]
        private var next = 0
        var knownChildCount = 0

        /// `typedNames` are the typed children the container writes; a
        /// fragment of the same name gives way to them unless the name is
        /// repeatable. A negative position is never written.
        init(_ unknownXML: OpaqueXMLNodes, path: [String], typedNames: [String]) {
            var nodes = unknownXML.nodes.filter { node in
                node.path == path && node.insertionIndex >= 0 && !Self.isSuperseded(node, by: typedNames)
            }
            if !zip(nodes, nodes.dropFirst()).allSatisfy({ $0.insertionIndex <= $1.insertionIndex }) {
                nodes = nodes.enumerated()
                    .sorted { ($0.element.insertionIndex, $0.offset) < ($1.element.insertionIndex, $1.offset) }
                    .map(\.element)
            }
            self.nodes = nodes
        }

        private static func isSuperseded(_ node: OpaqueXMLNodes.Node, by typedNames: [String]) -> Bool {
            guard let name = node.elementName, typedNames.contains(name) else { return false }
            return !ChildOrder.repeatable.contains(name)
        }

        /// The fragments at the current count. The writer asks for every
        /// count from 0 up, once each, so a cursor finds them.
        mutating func take() -> ArraySlice<OpaqueXMLNodes.Node> {
            let start = next
            while next < nodes.count, nodes[next].insertionIndex == knownChildCount {
                next += 1
            }
            return nodes[start..<next]
        }

        /// The fragments at or past the current count.
        mutating func takeRest() -> ArraySlice<OpaqueXMLNodes.Node> {
            defer { next = nodes.count }
            return nodes[next...]
        }
    }

    /// The fragments before the next typed child, then the child, built only
    /// now so protected values keep document order.
    private func typed(_ children: inout Fragments, _ child: () -> Void) {
        opaque(&children)
        child()
        children.knownChildCount += 1
    }

    private func opaque(_ children: inout Fragments) {
        for node in children.take() {
            fragment(node.xml)
        }
    }

    private func trailing(_ children: inout Fragments) {
        for node in children.takeRest() {
            fragment(node.xml)
        }
    }

    /// A fragment with the plaintext of every protected value masked, in
    /// order.
    private func fragment(_ xml: String) {
        var xml = xml
        xml.withUTF8 { bytes in
            XMLText.scanProtectedValues(in: bytes) { range in
                output.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[range]))
            } protected: { range in
                mask(XMLText.unescape(String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)))
            }
        }
    }
}

// MARK: - Typed children

// What each element writes, in `ChildOrder`. The writer emits these lists and
// `ChildLayout` counts them, so a new fragment is placed by the same children.

extension KDBXDocument.Meta {
    var layout: ChildLayout {
        var children: [TypedChild] = []
        if let days = maintenanceHistoryDays {
            children.append(TypedChild("MaintenanceHistoryDays") { $0.element("MaintenanceHistoryDays", plain: String(days)) })
        }
        if let recycleBin {
            children.append(TypedChild("RecycleBinUUID") { $0.element("RecycleBinUUID", uuid: recycleBin.uuid) })
        }
        if let items = historyMaxItems {
            children.append(TypedChild("HistoryMaxItems") { $0.element("HistoryMaxItems", plain: String(items)) })
        }
        if let size = historyMaxSize {
            children.append(TypedChild("HistoryMaxSize") { $0.element("HistoryMaxSize", plain: String(size)) })
        }
        return ChildLayout(order: ChildOrder.meta, children: ChildOrder.arranged(children, in: ChildOrder.meta))
    }
}

extension KDBXDocument.Group {
    var layout: ChildLayout {
        let group = self
        var children = [
            TypedChild("UUID") { $0.element("UUID", uuid: group.uuid) },
            TypedChild("Name") { $0.element("Name", text: group.name) },
        ]
        if let notes {
            children.append(TypedChild("Notes") { $0.element("Notes", text: notes) })
        }
        children.append(TypedChild("IconID") { $0.element("IconID", plain: String(group.iconID)) })
        if times.isWritten(unknownXML) {
            children.append(TypedChild("Times") { $0.times(group.times, group.unknownXML) })
        }
        children.append(TypedChild("IsExpanded") { $0.element("IsExpanded", plain: group.isExpanded ? "True" : "False") })
        if let enableSearching {
            children.append(TypedChild("EnableSearching") { $0.element("EnableSearching", plain: enableSearching.xmlText) })
        }
        if let tags {
            children.append(TypedChild("Tags") { $0.element("Tags", text: tags.joined(separator: ",")) })
        }
        children += entries.map { entry in TypedChild("Entry") { $0.entry(entry) } }
        children += groups.map { subgroup in TypedChild("Group") { $0.group(subgroup) } }
        return ChildLayout(order: ChildOrder.group, children: ChildOrder.arranged(children, in: ChildOrder.group))
    }
}

extension KDBXDocument.Entry {
    var layout: ChildLayout {
        let entry = self
        var children = [
            TypedChild("UUID") { $0.element("UUID", uuid: entry.uuid) },
            TypedChild("IconID") { $0.element("IconID", plain: String(entry.iconID)) },
        ]
        if let tags {
            children.append(TypedChild("Tags") { $0.element("Tags", text: tags.joined(separator: ",")) })
        }
        if times.isWritten(unknownXML) {
            children.append(TypedChild("Times") { $0.times(entry.times, entry.unknownXML) })
        }
        children += strings.map { field in TypedChild("String") { $0.string(field) } }
        if !history.isEmpty || unknownXML.contains(path: ["History"]) {
            children.append(TypedChild("History") { $0.history(entry.history, entry.unknownXML) })
        }
        return ChildLayout(
            order: ChildOrder.entry,
            children: ChildOrder.arranged(children, in: ChildOrder.entry),
            binaries: binaries
        )
    }
}

extension KDBXDocument.Times {
    var layout: ChildLayout {
        var children: [TypedChild] = []
        if let creationTime {
            children.append(TypedChild("CreationTime") { $0.element("CreationTime", date: creationTime) })
        }
        if let lastModificationTime {
            children.append(TypedChild("LastModificationTime") {
                $0.element("LastModificationTime", date: lastModificationTime)
            })
        }
        if let locationChanged {
            children.append(TypedChild("LocationChanged") { $0.element("LocationChanged", date: locationChanged) })
        }
        return ChildLayout(order: ChildOrder.times, children: ChildOrder.arranged(children, in: ChildOrder.times))
    }

    /// Whether the owner writes `<Times>`: for a typed date or a preserved child.
    func isWritten(_ ownerXML: OpaqueXMLNodes) -> Bool {
        creationTime != nil || lastModificationTime != nil || locationChanged != nil
            || ownerXML.contains(path: ["Times"])
    }
}
