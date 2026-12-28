import CryptoKit
import Foundation

/// A field that holds one value, so a merge of two entries has to choose when
/// they disagree.
enum EntryMergeField: String, CaseIterable, Codable, Sendable {
    case title, username, password, verificationCode
}

/// What a merge brings into the entry that stays, for the review screen.
/// Never the values themselves.
enum EntryMergeAddition: Hashable, Sendable {
    case title, username, password, verificationCode, passkey, notes
    case websites(Int)
    case customFields(Int)
    case tags(Int)
    case attachments(Int)
}

/// Combines two entries of one database into the target, which keeps its
/// identity, group, icon and place in the file.
///
/// Fields that can hold both sides keep both. A single-value field takes the
/// one that is filled in, and is a conflict when both are and differ. The
/// source goes to the recycle bin whole, so nothing it holds is lost.
struct EntryMerge {
    enum MergeError: Error, LocalizedError, Equatable {
        case sameEntry
        case bothHavePasskeys
        case recycledEntry

        var errorDescription: String? {
            switch self {
            case .sameEntry:
                String(localized: "An entry can’t be merged into itself.")
            case .bothHavePasskeys:
                String(localized: "Both entries have a passkey, and an entry can hold only one.")
            case .recycledEntry:
                String(localized: "Entries in the Recycle Bin can’t be merged.")
            }
        }
    }

    /// `target` with the source's data; its history and dates are the draft's to write.
    let merged: KPEntry
    /// Fields where both entries hold a different value, whichever one was taken.
    let conflicts: [EntryMergeField]
    let additions: [EntryMergeAddition]

    init(
        source: KPEntry,
        target: KPEntry,
        takingFromSource: Set<EntryMergeField> = [],
        binaryPoolFields: [Data]? = nil,
        sessionKey: SymmetricKey
    ) throws {
        guard source.id != target.id else { throw MergeError.sameEntry }
        guard try Self.passkeysAllowMerge(source: source, target: target, sessionKey: sessionKey) else {
            throw MergeError.bothHavePasskeys
        }
        var builder = Builder(
            source: source, target: target, takingFromSource: takingFromSource,
            binaryPoolFields: binaryPoolFields ?? [], sessionKey: sessionKey
        )
        try builder.mergeSingleValues()
        builder.mergeNotes()
        builder.mergePasskey()
        builder.mergeWebsites()
        builder.mergeCustomFields()
        builder.mergeTags()
        builder.mergeAttachments()
        merged = builder.result
        conflicts = builder.conflicts
        additions = builder.additions
    }

    /// False when both entries hold passkey data that differs: an entry stores
    /// one passkey, and dropping the other would lose a sign-in.
    static func passkeysAllowMerge(source: KPEntry, target: KPEntry, sessionKey: SymmetricKey) throws -> Bool {
        guard PasskeyCredential.hasStoredData(in: source), PasskeyCredential.hasStoredData(in: target) else { return true }
        func fields(_ entry: KPEntry) -> [String: String] {
            entry.customFields.filter { PasskeyCredential.allFieldKeys.contains($0.key) }
        }
        return try fields(source) == fields(target)
            && source.passkeyPrivateKey?.decrypt(using: sessionKey) == target.passkeyPrivateKey?.decrypt(using: sessionKey)
    }
}

// MARK: - Rules

private struct Builder {
    let source: KPEntry
    let target: KPEntry
    let takingFromSource: Set<EntryMergeField>
    let binaryPoolFields: [Data]
    let sessionKey: SymmetricKey
    var result: KPEntry
    var conflicts: [EntryMergeField] = []
    var additions: [EntryMergeAddition] = []

    init(source: KPEntry, target: KPEntry, takingFromSource: Set<EntryMergeField>, binaryPoolFields: [Data], sessionKey: SymmetricKey) {
        self.source = source
        self.target = target
        self.takingFromSource = takingFromSource
        self.binaryPoolFields = binaryPoolFields
        self.sessionKey = sessionKey
        result = target
    }

    // MARK: Single values

    private enum Choice { case target, fill, source }

    /// A value that is only a reference to the other entry never wins: after
    /// the merge it would point at itself or into the recycle bin.
    private mutating func choose(_ field: EntryMergeField, source sourceValue: String, target targetValue: String) -> Choice {
        if sourceValue.isEmpty || sourceValue == targetValue || Self.references(sourceValue, entry: target.id) { return .target }
        if targetValue.isEmpty || Self.references(targetValue, entry: source.id) { return .fill }
        conflicts.append(field)
        return takingFromSource.contains(field) ? .source : .target
    }

    mutating func mergeSingleValues() throws {
        if choose(.title, source: source.title, target: target.title) != .target {
            result.title = source.title
            adoptProtection(of: "Title")
            additions.append(.title)
        }
        if choose(.username, source: source.username, target: target.username) != .target {
            result.username = source.username
            adoptProtection(of: ProtectedStandardField.username.key)
            additions.append(.username)
        }

        let passwordChoice = choose(
            .password,
            source: try source.password.decrypt(using: sessionKey),
            target: try target.password.decrypt(using: sessionKey)
        )
        if passwordChoice != .target {
            result.password = source.password
            additions.append(.password)
            // The expiry date belongs to the password it was set for.
            if let expiryTime = source.enabledExpiryTime {
                result = EntryExpiryXML.entry(result, expiring: .at(expiryTime))
            } else if passwordChoice == .source {
                result = EntryExpiryXML.entry(result, expiring: .never)
            }
        }
        try mergeVerificationCode()
    }

    private mutating func mergeVerificationCode() throws {
        guard source.totpConfig != nil || source.otpURL?.isEmpty == false else { return }
        if target.totpConfig != nil || target.otpURL?.isEmpty == false {
            guard try codeIdentity(of: source) != codeIdentity(of: target) else { return }
            conflicts.append(.verificationCode)
            guard takingFromSource.contains(.verificationCode) else { return }
        }
        result.totpConfig = source.totpConfig
        result.otpURL = source.otpURL
        adoptProtection(of: "otp")
        // A KeeOTP field keeps its own name, which a custom field of the target may already use.
        if let fieldName = source.totpConfig?.keeOTPSource?.fieldName, fieldName != "otp" {
            if let occupied = result.customFields.removeValue(forKey: fieldName) {
                let wasProtected = result.protectedStringKeys.contains(fieldName)
                result.customFieldOrder.removeAll { $0 == fieldName }
                addCustomField(freeKey(for: fieldName), value: occupied, isProtected: wasProtected)
            }
            adoptProtection(of: fieldName)
        }
        additions.append(.verificationCode)
    }

    private struct CodeIdentity: Equatable {
        var secret: Data?
        var period = 0
        var digits = 0
        var algorithm: TOTPAlgorithm?
        /// Only for a stored value KeeForge cannot read as a code.
        var unreadable: String?
    }

    private func codeIdentity(of entry: KPEntry) throws -> CodeIdentity {
        guard let config = entry.totpConfig else { return CodeIdentity(unreadable: entry.otpURL) }
        let text = try config.secret.decrypt(using: sessionKey)
        let decoded = try config.decodedSecret?.decryptData(using: sessionKey) ?? TOTPGenerator.base32Decode(text)
        return CodeIdentity(
            secret: decoded, period: config.period, digits: config.digits, algorithm: config.algorithm,
            unreadable: decoded?.isEmpty == false ? nil : text
        )
    }

    // MARK: Values that keep both

    mutating func mergeNotes() {
        guard !source.notes.isEmpty, !target.notes.contains(source.notes),
              !Self.references(source.notes, entry: target.id) else { return }
        result.notes = target.notes.isEmpty || Self.references(target.notes, entry: source.id)
            ? source.notes
            : target.notes + "\n\n" + source.notes
        adoptProtection(of: ProtectedStandardField.notes.key)
        additions.append(.notes)
    }

    mutating func mergePasskey() {
        guard PasskeyCredential.hasStoredData(in: source), !PasskeyCredential.hasStoredData(in: target) else { return }
        result = PasskeyCredential.copyingStoredData(from: source, to: result)
        additions.append(.passkey)
    }

    /// The target's website stays the main one; the source's become additional ones.
    mutating func mergeWebsites() {
        var added = 0
        let sourceFields = source.customFields.keys.filter(Self.isWebsiteKey).sorted()
        let websites = [(source.url, source.isProtected(.url))]
            + sourceFields.map { (source.customFields[$0] ?? "", source.protectedStringKeys.contains($0)) }

        for (value, isProtected) in websites where !value.isEmpty && !Self.references(value, entry: target.id) {
            if result.url.isEmpty || Self.references(result.url, entry: source.id) {
                result.url = value
                if isProtected { result.protectedStringKeys.insert(ProtectedStandardField.url.key) }
            } else if !isCovered(value) {
                var index = 1
                while result.customFields["KP2A_URL_\(index)"] != nil { index += 1 }
                addCustomField("KP2A_URL_\(index)", value: value, isProtected: isProtected)
            } else {
                continue
            }
            added += 1
        }
        if added > 0 { additions.append(.websites(added)) }
    }

    /// Whether the merged entry already lists `website`, or a page of the site it names bare.
    private func isCovered(_ website: String) -> Bool {
        let candidate = Self.normalizedWebsite(website)
        let existing = ([result.url] + result.customFields.filter { Self.isWebsiteKey($0.key) }.values)
            .map(Self.normalizedWebsite)
        return existing.contains(candidate)
            || (!candidate.contains("/") && existing.contains { $0.hasPrefix(candidate + "/") })
    }

    private static func normalizedWebsite(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("https://") { text.removeFirst("https://".count) }
        if text.hasSuffix("/") { text.removeLast() }
        // Only the host is case-insensitive.
        let hostEnd = text.firstIndex(of: "/") ?? text.endIndex
        return text[..<hostEnd].lowercased() + text[hostEnd...]
    }

    private static func isWebsiteKey(_ key: String) -> Bool {
        key == "KP2A_URL" || key.hasPrefix("KP2A_URL_")
    }

    mutating func mergeCustomFields() {
        var added = 0
        let keys = source.orderedCustomFieldKeys(in: Set(source.customFields.keys)).filter {
            !PasskeyCredential.allFieldKeys.contains($0) && !Self.isWebsiteKey($0)
        }
        for key in keys {
            guard let value = source.customFields[key] else { continue }
            let isProtected = source.protectedStringKeys.contains(key)
            // The merged code may own a field of this name outside `customFields`.
            let isCodeField = key == result.totpConfig?.keeOTPSource?.fieldName
            guard isCodeField || result.customFields[key] != nil else {
                addCustomField(key, value: value, isProtected: isProtected)
                added += 1
                continue
            }
            let existing = result.customFields[key] ?? ""
            if value.isEmpty || value == existing { continue }
            if existing.isEmpty, !isCodeField {
                result.customFields[key] = value
                if isProtected { result.protectedStringKeys.insert(key) }
            } else {
                addCustomField(freeKey(for: key), value: value, isProtected: isProtected)
            }
            added += 1
        }
        if added > 0 { additions.append(.customFields(added)) }
    }

    mutating func mergeTags() {
        var added = 0
        for tag in source.tags where !result.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            result.tags.append(tag)
            added += 1
        }
        if added > 0 { additions.append(.tags(added)) }
    }

    /// Both entries point into the same binary pool, so a reference is all that moves.
    mutating func mergeAttachments() {
        var added = 0
        for attachment in source.attachments {
            let isPresent = result.attachments.contains {
                $0.name == attachment.name && ($0.ref == attachment.ref || hasSameBytes($0.ref, attachment.ref))
            }
            guard !isPresent else { continue }
            result.attachments.append(KPAttachment(
                name: freeAttachmentName(for: attachment.name),
                ref: attachment.ref,
                insertionIndex: result.attachments.last?.insertionIndex ?? KDBXWriter.attachmentInsertionIndexAfterNotes(for: result)
            ))
            added += 1
        }
        if added > 0 { additions.append(.attachments(added)) }
    }

    private func hasSameBytes(_ lhs: Int, _ rhs: Int) -> Bool {
        guard binaryPoolFields.indices.contains(lhs), binaryPoolFields.indices.contains(rhs) else { return false }
        return binaryPoolFields[lhs].dropFirst() == binaryPoolFields[rhs].dropFirst()
    }

    // MARK: Helpers

    private mutating func adoptProtection(of key: String) {
        if source.protectedStringKeys.contains(key) { result.protectedStringKeys.insert(key) }
    }

    private mutating func addCustomField(_ key: String, value: String, isProtected: Bool) {
        result.customFields[key] = value
        if !result.customFieldOrder.contains(key) { result.customFieldOrder.append(key) }
        if isProtected {
            result.protectedStringKeys.insert(key)
        } else {
            result.protectedStringKeys.remove(key)
        }
    }

    private func freeKey(for key: String) -> String {
        let taken = Set(result.customFields.keys).union(source.customFields.keys)
            .union([result.totpConfig?.keeOTPSource?.fieldName].compactMap { $0 })
        return Self.freeName(for: key, isTaken: taken.contains)
    }

    private func freeAttachmentName(for name: String) -> String {
        let taken = Set(result.attachments.map(\.name))
        guard taken.contains(name) else { return name }
        let file = name as NSString
        let suffix = file.pathExtension.isEmpty ? "" : "." + file.pathExtension
        return Self.freeName(for: String(name.dropLast(suffix.count)), suffix: suffix,
                             isTaken: taken.union(source.attachments.map(\.name)).contains)
    }

    private static func freeName(for name: String, suffix: String = "", isTaken: (String) -> Bool) -> String {
        var number = 2
        while isTaken("\(name) (\(number))\(suffix)") { number += 1 }
        return "\(name) (\(number))\(suffix)"
    }

    /// Whether `value` holds a `{REF:…@I:…}` to the entry with this ID.
    private static func references(_ value: String, entry id: UUID) -> Bool {
        FieldReferenceResolver.containsReference(value)
            && value.range(of: "@I:" + id.uuidString.replacingOccurrences(of: "-", with: ""), options: .caseInsensitive) != nil
    }
}
