import CryptoKit
import Foundation
import Observation
import OneTimeCodes

@MainActor @Observable
final class EntryEditViewModel {
    let id = UUID()

    struct CustomField: Identifiable, Equatable, Sendable {
        let id: UUID
        var key: String
        var value: String
        /// Carried per field rather than per key so a renamed field stays
        /// protected under its new name.
        var isProtected: Bool

        init(id: UUID = UUID(), key: String = "", value: String = "", isProtected: Bool = false) {
            self.id = id
            self.key = key
            self.value = value
            self.isProtected = isProtected
        }

        var opensNumericKeyboard: Bool { key == EntryTemplate.cardNumberKey }
    }

    /// A further website for the entry. KeePass has no standard field for
    /// one, so it is stored the way KeePass2Android stores it and KeePassXC
    /// reads it: an unprotected `KP2A_URL_<n>` string field.
    struct AdditionalURL: Identifiable, Equatable, Sendable {
        let id: UUID
        let key: String
        var value: String

        init(id: UUID = UUID(), key: String, value: String = "") {
            self.id = id
            self.key = key
            self.value = value
        }
    }

    struct Attachment: Identifiable, Equatable, Sendable {
        enum Source: Equatable, Sendable {
            case existing(KPAttachment)
            case new(Data)
        }

        let id: UUID
        let name: String
        let source: Source

        init(id: UUID = UUID(), name: String, source: Source) {
            self.id = id
            self.name = name
            self.source = source
        }

        /// By identity: every field is immutable, and `isDirty` runs on each
        /// render, where comparing file bytes would be wasted work.
        static func == (lhs: Attachment, rhs: Attachment) -> Bool {
            lhs.id == rhs.id
        }
    }

    /// Keys a custom field must not take: the standard fields, and the ones
    /// KeeForge writes itself for TOTP and passkeys. Reusing one would write a
    /// second `<String>` under the same key, or be dropped on save.
    private static let reservedCustomFieldKeys = Set([
        "Title", "UserName", "Password", "URL", "Notes", "otp", "TOTP Seed", "TOTP Settings",
    ]).union(PasskeyCredential.allFieldKeys)
    /// The parser reads a `key=` value under these names as KeeOTP storage.
    private static let keeOTPCandidateKeys: Set<String> = ["OTP", "Otp"]
    nonisolated static let additionalURLKeyPrefix = "KP2A_URL_"

    enum Mode: Sendable, Equatable {
        case create(parentGroupID: UUID)
        case edit(entryID: UUID)
    }

    struct Snapshot: Equatable, Sendable {
        var title: String
        var username: String
        var password: String
        var url: String
        var additionalURLs: [AdditionalURL]
        var notes: String
        var tags: [String]
        var customFields: [CustomField]
        var totpSecret: String
        var totpPeriod: Int
        var totpDigits: Int
        var totpAlgorithm: TOTPAlgorithm
        var enrolledOTPAuthURI: String?
        var expiry: Date?
        var attachments: [Attachment]
    }

    /// Mutable only in its `.create` payload: the destination group is a
    /// field of the New Entry form, not a fixed property of the session.
    private(set) var mode: Mode
    let passkeyCredential: PasskeyCredential?
    /// Whether the form opened prefilled from an existing entry — the
    /// Duplicate flow. Its password is already a stored secret, so it hides
    /// and authenticates like an edit rather than like a freshly typed one.
    let isSeededFromExistingEntry: Bool
    let unknownXMLNodeCount: Int
    /// Only a blank New Entry form offers templates; a duplicate or a code setup already has its fields.
    let offersTemplates: Bool
    private(set) var template: EntryTemplate = .login
    /// The rows a template added, with the name it gave each. While a row keeps that name and
    /// has no value it is a placeholder: it writes nothing, and switching templates removes it.
    private var templateFieldKeys: [UUID: String] = [:]

    var title: String
    var username: String
    var password: String
    var url: String
    /// The entry's further websites in the order the detail screen numbers
    /// them, new ones appended. A row left empty is not written.
    var additionalURLs: [AdditionalURL]
    var notes: String
    /// Tags the user has committed, rendered as removable pills. Order is the
    /// order they arrived in — the file's own order when seeded — and identity
    /// is exact-string, so `Work` and `work` are two pills.
    private(set) var tags: [String]
    /// The tag being typed, not yet committed to a pill. It still counts
    /// toward the payload and toward suggestion exclusion, so saving straight
    /// from a half-typed field never loses the tag.
    var pendingTagText: String = ""
    var customFields: [CustomField]
    var totpSecret: String
    var totpPeriod: Int
    var totpDigits: Int
    var totpAlgorithm: TOTPAlgorithm
    /// The entry's attachments in file order, new files appended.
    private(set) var attachments: [Attachment]
    /// The verbatim `otpauth://` URI this editing session enrolled from, nil
    /// otherwise. Whether it reaches the payload is decided at payload time,
    /// so later field edits need no invalidation bookkeeping.
    private var enrolledOTPAuthURI: String?
    var expires: Bool
    /// Kept while `expires` is off, so switching it back on returns the date
    /// the user had picked.
    var expiryDate: Date

    private let preservedCustomFields: [String: String]
    private let seededCustomFieldKeys: Set<String>
    private let originalCustomFieldOrder: [String]
    private let originalProtectedStringKeys: Set<String>
    /// The source entry's protected User Name, URL and Notes: masked in the form behind the reveal
    /// gate, and kept protected by the save, including a duplicate's.
    let protectedStandardFields: Set<ProtectedStandardField>
    private let originalSnapshot: Snapshot
    private let decodedTOTPSecret: Data?
    private let keeOTPSource: KeeOTPSource?
    /// The database's distinct tags as of the moment the editor opened, already
    /// in display order. A snapshot on purpose: the editor is modal over a
    /// stable tree, so the strip does not chase concurrent external changes —
    /// only the user's own typing moves it.
    private let knownTags: [String]
    /// The tags this entry's location already grants it, from its group and
    /// that group's ancestors. Suggesting one would offer a no-op, so they are
    /// excluded. Re-supplied by `setCreateDestination(to:inheritedTags:)` when
    /// a New Entry form is aimed at a different group; an entry being edited
    /// cannot move, so there it stays as it opened.
    private var inheritedTags: Set<String>

    init(
        mode: Mode,
        title: String = "",
        username: String = "",
        password: String = "",
        url: String = "",
        additionalURLs: [AdditionalURL] = [],
        notes: String = "",
        tags: [String] = [],
        knownTags: [String] = [],
        inheritedTags: [String] = [],
        editableCustomFields: [CustomField] = [],
        preservedCustomFields: [String: String] = [:],
        originalCustomFieldOrder: [String] = [],
        originalProtectedStringKeys: Set<String> = [],
        protectedStandardFields: Set<ProtectedStandardField> = [],
        totpSecret: String = "",
        totpDecodedSecret: Data? = nil,
        keeOTPSource: KeeOTPSource? = nil,
        totpPeriod: Int = 30,
        totpDigits: Int = 6,
        totpAlgorithm: TOTPAlgorithm = .sha1,
        expiryTime: Date? = nil,
        attachments: [KPAttachment] = [],
        passkeyCredential: PasskeyCredential? = nil,
        unknownXMLNodeCount: Int = 0,
        isSeededFromExistingEntry: Bool = false,
        offersTemplates: Bool = false
    ) {
        self.mode = mode
        self.title = title
        self.username = username
        self.password = password
        self.url = url
        self.additionalURLs = additionalURLs
        self.notes = notes
        self.tags = TagNormalizer.tags(from: tags)
        self.knownTags = knownTags
        self.inheritedTags = Set(inheritedTags)
        self.customFields = editableCustomFields
        self.preservedCustomFields = preservedCustomFields
        self.originalCustomFieldOrder = originalCustomFieldOrder
        self.seededCustomFieldKeys = Set(editableCustomFields.map(\.key))
        self.originalProtectedStringKeys = originalProtectedStringKeys
        self.protectedStandardFields = protectedStandardFields
        self.totpSecret = totpSecret
        self.decodedTOTPSecret = totpDecodedSecret
        self.keeOTPSource = keeOTPSource
        self.totpPeriod = totpPeriod
        self.totpDigits = totpDigits
        self.totpAlgorithm = totpAlgorithm
        self.expires = expiryTime != nil
        // KeePass 2.x parity: without a changed date, turning Expires on expires the entry.
        self.expiryDate = expiryTime ?? Calendar.current.startOfDay(for: .now)
        let seededAttachments = attachments.map { Attachment(name: $0.name, source: .existing($0)) }
        self.attachments = seededAttachments
        self.passkeyCredential = passkeyCredential
        self.unknownXMLNodeCount = unknownXMLNodeCount
        self.isSeededFromExistingEntry = isSeededFromExistingEntry
        self.offersTemplates = offersTemplates
        // A create-mode form has nothing saved behind it, so its baseline is
        // the empty entry even when it opens prefilled from another one. That
        // is what lets a duplicate be saved without an edit, and what makes
        // Cancel offer to discard it.
        switch mode {
        case .create:
            originalSnapshot = Snapshot(
                title: "",
                username: "",
                password: "",
                url: "",
                additionalURLs: [],
                notes: "",
                tags: [],
                customFields: [],
                totpSecret: "",
                totpPeriod: 30,
                totpDigits: 6,
                totpAlgorithm: .sha1,
                enrolledOTPAuthURI: nil,
                expiry: nil,
                attachments: []
            )
        case .edit:
            originalSnapshot = Snapshot(
                title: title,
                username: username,
                password: password,
                url: url,
                additionalURLs: Self.written(additionalURLs),
                notes: notes,
                tags: TagNormalizer.tags(from: tags),
                customFields: editableCustomFields,
                totpSecret: totpSecret,
                totpPeriod: totpPeriod,
                totpDigits: totpDigits,
                totpAlgorithm: totpAlgorithm,
                enrolledOTPAuthURI: nil,
                expiry: expiryTime,
                attachments: seededAttachments
            )
        }
    }

    convenience init(
        createIn parentGroupID: UUID,
        knownTags: [String] = [],
        inheritedTags: [String] = [],
        offersTemplates: Bool = false
    ) {
        self.init(
            mode: .create(parentGroupID: parentGroupID),
            knownTags: knownTags,
            inheritedTags: inheritedTags,
            offersTemplates: offersTemplates
        )
    }

    convenience init(
        editing entry: KPEntry,
        sessionKey: SymmetricKey,
        knownTags: [String] = [],
        inheritedTags: [String] = []
    ) {
        let editableCustomFields = Self.editableCustomFields(of: entry)
        let preservedCustomFields = entry.customFields.filter {
            PasskeyCredential.allFieldKeys.contains($0.key) || $0.key == entry.totpConfig?.keeOTPSource?.fieldName
        }
        let password = (try? entry.password.decrypt(using: sessionKey)) ?? ""
        let totpSecret = (try? entry.totpConfig?.secret.decrypt(using: sessionKey)) ?? ""
        let decodedTOTPSecret: Data?
        if let encryptedDecodedSecret = entry.totpConfig?.decodedSecret {
            decodedTOTPSecret = try? encryptedDecodedSecret.decryptData(using: sessionKey)
        } else {
            decodedTOTPSecret = nil
        }

        self.init(
            mode: .edit(entryID: entry.id),
            title: entry.title,
            username: entry.username,
            password: password,
            url: entry.url,
            additionalURLs: Self.additionalURLs(of: entry),
            notes: entry.notes,
            tags: entry.tags,
            knownTags: knownTags,
            inheritedTags: inheritedTags,
            editableCustomFields: editableCustomFields,
            preservedCustomFields: preservedCustomFields,
            originalCustomFieldOrder: entry.customFieldOrder,
            originalProtectedStringKeys: entry.protectedStringKeys,
            protectedStandardFields: Self.protectedStandardFields(of: entry),
            totpSecret: totpSecret,
            totpDecodedSecret: decodedTOTPSecret,
            keeOTPSource: entry.totpConfig?.keeOTPSource,
            totpPeriod: entry.totpConfig?.period ?? 30,
            totpDigits: entry.totpConfig?.digits ?? 6,
            totpAlgorithm: entry.totpConfig?.algorithm ?? .sha1,
            expiryTime: entry.enabledExpiryTime,
            attachments: entry.attachments,
            passkeyCredential: entry.passkeyCredential,
            unknownXMLNodeCount: entry.unknownXML.nodes.count
        )
    }

    /// A New Entry form prefilled from `entry`, for the Duplicate action.
    ///
    /// Only what the entry editor itself owns is carried over: the basics,
    /// tags, editable custom fields, and the TOTP configuration. The copy is a
    /// new entry, so the original's passkey credential, unknown KeePass XML,
    /// attachments, history, icon, and legacy KeeOTP storage stay with it — a
    /// second entry claiming the same passkey would be a credential the site
    /// never registered.
    convenience init(
        duplicating entry: KPEntry,
        sessionKey: SymmetricKey,
        into parentGroupID: UUID,
        knownTags: [String] = [],
        inheritedTags: [String] = []
    ) {
        let editableCustomFields = Self.editableCustomFields(of: entry)
        let password = (try? entry.password.decrypt(using: sessionKey)) ?? ""
        let totpSecret = Self.base32TOTPSecret(of: entry, sessionKey: sessionKey)

        self.init(
            mode: .create(parentGroupID: parentGroupID),
            title: Self.duplicateTitle(for: entry.title),
            username: entry.username,
            password: password,
            url: entry.url,
            additionalURLs: Self.additionalURLs(of: entry),
            notes: entry.notes,
            tags: entry.tags,
            knownTags: knownTags,
            inheritedTags: inheritedTags,
            editableCustomFields: editableCustomFields,
            protectedStandardFields: Self.protectedStandardFields(of: entry),
            totpSecret: totpSecret,
            totpPeriod: entry.totpConfig?.period ?? 30,
            totpDigits: entry.totpConfig?.digits ?? 6,
            totpAlgorithm: entry.totpConfig?.algorithm ?? .sha1,
            isSeededFromExistingEntry: true
        )
    }

    /// A copy stores its secret as Base32, so one the entry keeps in another
    /// encoding is converted; one that does not decode is left out.
    private static func base32TOTPSecret(of entry: KPEntry, sessionKey: SymmetricKey) -> String {
        guard let config = entry.totpConfig else { return "" }
        guard config.decodedSecret != nil else {
            return (try? config.secret.decrypt(using: sessionKey)) ?? ""
        }
        return TOTPGenerator.parameters(for: config, sessionKey: sessionKey)
            .map { Base32.encode($0.secret) } ?? ""
    }

    private static func protectedStandardFields(of entry: KPEntry) -> Set<ProtectedStandardField> {
        Set(ProtectedStandardField.allCases.filter(entry.isProtected))
    }

    private static func editableCustomFields(of entry: KPEntry) -> [CustomField] {
        orderedCustomFieldsOutsideURLRows(of: entry)
            .map {
                CustomField(key: $0.key, value: $0.value, isProtected: entry.protectedStringKeys.contains($0.key))
            }
    }

    static func orderedCustomFieldsOutsideURLRows(of entry: KPEntry) -> [(key: String, value: String)] {
        let fields = customFieldsOutsideURLRows(of: entry)
        return entry.orderedCustomFieldKeys(in: Set(fields.keys)).map { ($0, fields[$0] ?? "") }
    }

    /// The custom fields left for the Custom Fields section, here and on the
    /// detail screen, once the ones shown as URL rows are taken out.
    /// An empty `KP2A_URL_*` field stays a custom field so a save never drops it unasked, and a
    /// protected one stays there to keep its value concealed (`KPEntry.additionalURLFields`).
    static func customFieldsOutsideURLRows(of entry: KPEntry) -> [String: String] {
        let urlKeys = Set(entry.additionalURLFields.map(\.key))
        return entry.displayCustomFields.filter { urlKeys.contains($0.key) == false }
    }

    /// In `KPEntry.additionalURLs` order, so row numbers match the detail screen.
    private static func additionalURLs(of entry: KPEntry) -> [AdditionalURL] {
        entry.additionalURLFields.map { AdditionalURL(key: $0.key, value: $0.value) }
    }

    private static func written(_ additionalURLs: [AdditionalURL]) -> [AdditionalURL] {
        additionalURLs.filter { $0.value.isEmpty == false }
    }

    /// Marks the copy apart from its source in the list it lands in. An
    /// untitled entry stays untitled rather than becoming a bare "copy".
    private static func duplicateTitle(for title: String) -> String {
        guard title.isEmpty == false else { return "" }
        return String(localized: "\(title) copy")
    }

    /// The group a New Entry form will save into; `nil` while editing.
    var createDestinationGroupID: UUID? {
        guard case .create(let parentGroupID) = mode else { return nil }
        return parentGroupID
    }

    /// Retargets a New Entry form at another group, with that group's
    /// inherited tags so the suggestion strip keeps matching where the entry
    /// is actually going. Ignored while editing: an entry moves through the
    /// Move to Group flow, not through its editor.
    func setCreateDestination(to groupID: UUID, inheritedTags: [String]) {
        guard case .create = mode else { return }
        mode = .create(parentGroupID: groupID)
        self.inheritedTags = Set(inheritedTags)
    }

    var isDirty: Bool {
        currentSnapshot != originalSnapshot
    }

    var canSave: Bool {
        guard saveBlockedMessage == nil else { return false }
        switch mode {
        case .create:
            return isDirty
        case .edit:
            return isDirty
        }
    }

    /// The digit counts this entry can actually store: a KeeOTP-sourced entry
    /// keeps its legacy query, whose `size` the parser only accepts as 6 or 8.
    var supportedTOTPDigits: [Int] {
        keeOTPSource == nil ? [6, 7, 8] : [6, 8]
    }

    /// KeeOTP edits outside its supported digit counts would revert to the
    /// original configuration, so the editor blocks them before saving.
    var unsupportedTOTPDigitsMessage: String? {
        guard supportedTOTPDigits.contains(totpDigits) == false else { return nil }
        guard keeOTPSource != nil else {
            return String(localized: "KeeForge supports 6-, 7-, or 8-digit verification codes.")
        }
        return String(localized: "This entry stores its code in the legacy KeeOTP format, which only supports 6- or 8-digit codes.")
    }

    struct TOTPPreview {
        let parameters: TOTPParameters

        var period: Int { parameters.period }

        func code(at date: Date) -> String {
            TOTP.code(for: parameters, at: date)
        }

        func secondsRemaining(at date: Date) -> Int {
            TOTP.secondsRemaining(period: parameters.period, at: date)
        }
    }

    /// The code the entry will generate once saved, so a new setup can be
    /// confirmed with the service first. Built from the configuration Save
    /// writes rather than the raw fields, because a KeeOTP entry can revert
    /// an edit on save. Nil when the secret does not decode, or while the
    /// digit count blocks the save.
    var totpPreview: TOTPPreview? {
        guard unsupportedTOTPDigitsMessage == nil,
              let configuration = normalizedTOTPConfiguration() else { return nil }
        // `TOTPGenerator` decrypts secrets only out of `EncryptedValue`s; a
        // throwaway key keeps the preview on the exact path a saved entry takes.
        let key = SymmetricKey(size: .bits256)
        guard let config = try? TOTPConfig(
                  secret: EncryptedValue.encrypt(configuration.secret, using: key),
                  decodedSecret: configuration.decodedSecret.map { try EncryptedValue.encrypt($0, using: key) },
                  keeOTPSource: configuration.keeOTPSource,
                  period: configuration.period,
                  digits: configuration.digits,
                  algorithm: configuration.algorithm
              ),
              let parameters = TOTPGenerator.parameters(for: config, sessionKey: key) else { return nil }
        return TOTPPreview(parameters: parameters)
    }

    /// A password the user is about to type is shown; one that came out of
    /// the database — an edit, or a duplicate — starts hidden.
    var isPasswordInitiallyVisible: Bool {
        if case .create = mode { return isSeededFromExistingEntry == false }
        return false
    }

    var requiresAuthenticationToRevealPassword: Bool {
        if case .edit = mode { return true }
        return isSeededFromExistingEntry
    }

    func isProtected(_ field: ProtectedStandardField) -> Bool {
        protectedStandardFields.contains(field)
    }

    func value(of field: ProtectedStandardField) -> String {
        switch field {
        case .username: username
        case .url: url
        case .notes: notes
        }
    }

    var entryDraftPayload: EntryDraftPayload {
        EntryDraftPayload(
            title: title,
            username: username,
            password: password,
            url: url,
            notes: notes,
            customFields: mergedCustomFields(),
            customFieldOrder: orderedCustomFieldNames(),
            protectedCustomFieldKeys: protectedCustomFieldKeys(),
            protectedStandardFields: protectedStandardFields,
            tags: normalizedTags(),
            totpConfig: normalizedTOTPConfiguration(),
            expiry: expires ? .at(expiryDate) : .never,
            attachments: attachmentPayloads()
        )
    }

    /// Whether the picked date has already passed, so saving would show the
    /// entry as expired.
    var isExpiryDateInPast: Bool {
        expires && expiryDate <= .now
    }

    /// Turns expiration on, `months` calendar months from `now`.
    func applyExpiryPreset(months: Int, from now: Date = .now) {
        expires = true
        expiryDate = Self.date(months: months, after: now)
    }

    /// The known tags worth offering for this entry: `knownTags` minus the tags
    /// the entry already carries — committed pills and the pending token alike
    /// — and minus the ones inherited from the entry's groups. The applied side
    /// is re-read on every access rather than cached, so a chip leaves the strip
    /// the moment its tag lands and comes back when the pill is removed again.
    ///
    /// Exclusion is exact-string like the rest of the tag surface: typing
    /// `work` leaves `Work` on offer, because they are two tags.
    var tagSuggestions: [String] {
        let appliedTags = Set(normalizedTags())
        return knownTags.filter { tag in
            appliedTags.contains(tag) == false && inheritedTags.contains(tag) == false
        }
    }

    /// Commits what is in the field, splitting it on every separator, so a
    /// typed `a, b` and a pasted `a;b` both land as two pills.
    ///
    /// Committing is deliberately never triggered from the field's setter.
    /// Rewriting a `TextField`'s bound text while the user is typing races the
    /// keystrokes still in flight and silently loses them (reproduced: typing
    /// `alpha,beta,gam` kept only `alpha` and dropped four characters). Return,
    /// or tapping a suggestion, is a pause in typing, so rewriting is safe
    /// there. Anything left uncommitted still reaches the payload.
    func commitPendingTag() {
        appendTags(TagNormalizer.tags(fromText: pendingTagText))
        pendingTagText = ""
    }

    /// Adds `tag` as a committed pill, exactly as typing it and pressing Return
    /// would. A half-typed token is committed first, so pills end up in the
    /// order the user acted rather than jumping the tapped tag ahead of it.
    ///
    /// A tag the entry already carries is left alone: `tagSuggestions` stops
    /// offering it, but a stale render must not be able to double it up.
    func appendTagSuggestion(_ tag: String) {
        commitPendingTag()
        appendTags([tag])
    }

    /// Drops a committed pill. Unknown tags are ignored, so a stale render
    /// cannot remove something the user already removed.
    func removeTag(_ tag: String) {
        tags.removeAll { $0 == tag }
    }

    /// Dedupes against the committed pills only, never `normalizedTags()`:
    /// every caller is in the act of turning the pending token into a pill, and
    /// counting that token as already-applied would make committing it look
    /// like a duplicate and drop it on the floor.
    private func appendTags(_ newTags: [String]) {
        guard newTags.isEmpty == false else { return }

        var applied = Set(tags)
        for tag in newTags where applied.insert(tag).inserted {
            tags.append(tag)
        }
    }


    /// Fills the TOTP form from a parsed enrollment URI. KeeOTP-sourced
    /// entries keep their query-rewrite path, so the URI itself is only
    /// retained for verbatim storage when no legacy source owns the config.
    /// An empty title or user name is filled from the link's issuer and
    /// account name; one the user already has is kept.
    func applyOTPAuthURI(_ uri: OTPAuthURI) {
        let issuer = Self.withoutFieldReference(uri.issuer)
        let accountName = Self.withoutFieldReference(uri.accountName)
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let suggestedTitle = issuer ?? accountName {
            title = suggestedTitle
        }
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let accountName {
            username = accountName
        }
        totpSecret = uri.secret
        totpPeriod = uri.period
        totpDigits = uri.digits
        totpAlgorithm = uri.algorithm
        enrolledOTPAuthURI = keeOTPSource == nil ? uri.rawURI : nil
    }

    /// The link's sender chooses these, and a fill resolves `{REF:…}`.
    private static func withoutFieldReference(_ value: String?) -> String? {
        guard let value, FieldReferenceResolver.containsReference(value) == false else { return nil }
        return value
    }

    /// Parses `text` as an `otpauth://` setup link and fills the form on
    /// success; returns the parse error — leaving the form untouched —
    /// otherwise.
    @discardableResult
    func applySetupLink(_ text: String) -> OTPAuthURIError? {
        let uri: OTPAuthURI
        do {
            uri = try OTPAuthURI(string: text)
        } catch let error as OTPAuthURIError {
            return error
        } catch {
            return .notAnOTPAuthURI
        }
        applyOTPAuthURI(uri)
        return nil
    }

    /// The Mac "Set Up Verification Code" input: text with a URL scheme is a setup link and
    /// returns its parse error, leaving the form untouched; any other text is a setup key, stored
    /// canonical when it is Base32 and as typed otherwise, so the preview reports an invalid key.
    /// Blank text changes nothing.
    @discardableResult
    func applySetupInput(_ text: String) -> OTPAuthURIError? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        if URLComponents(string: trimmed)?.scheme != nil {
            return applySetupLink(trimmed)
        }
        let compact = String(trimmed.unicodeScalars.filter { CharacterSet.whitespacesAndNewlines.contains($0) == false })
        var unpadded = compact
        while unpadded.hasSuffix("=") { unpadded.removeLast() }
        totpSecret = Base32.canonicalSecret(unpadded) ?? compact
        enrolledOTPAuthURI = nil
        return nil
    }

    static func setupLinkMessage(for error: OTPAuthURIError) -> String {
        switch error {
        case .notAnOTPAuthURI:
            String(localized: "This isn't an otpauth:// setup link.")
        case .unsupportedType:
            String(localized: "This setup link uses an unsupported code type. Only time-based (TOTP) codes are supported.")
        case .missingOrInvalidSecret:
            String(localized: "This setup link doesn't contain a valid secret.")
        case .invalidParameter:
            String(localized: "This setup link contains an invalid parameter.")
        }
    }

    func removeTOTP() {
        totpSecret = ""
        enrolledOTPAuthURI = nil
        totpPeriod = 30
        totpDigits = 6
        totpAlgorithm = .sha1
    }

    /// Appends a file as a new attachment. KeePassXC keys an entry's
    /// attachments by name and would keep only one of two that share it, so a
    /// taken name gets a numbered suffix, as Finder does for copies.
    func addAttachment(named name: String, data: Data) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? String(localized: "Attachment") : trimmed
        let takenNames = Set(attachments.map(\.name))
        attachments.append(Attachment(
            name: Self.uniqueAttachmentName(baseName, avoiding: takenNames),
            source: .new(data)
        ))
    }

    func removeAttachment(id: UUID) {
        attachments.removeAll { $0.id == id }
    }

    func attachmentImportByteBudget(availableByteCount: Int) -> Int {
        attachments.reduce(max(0, availableByteCount)) { remaining, attachment in
            guard case .new(let data) = attachment.source else { return remaining }
            return max(0, remaining - data.count)
        }
    }

    private static func uniqueAttachmentName(_ name: String, avoiding takenNames: Set<String>) -> String {
        guard takenNames.contains(name) else { return name }
        let pathExtension = (name as NSString).pathExtension
        let stem = pathExtension.isEmpty ? name : (name as NSString).deletingPathExtension
        var counter = 2
        while true {
            let candidate = pathExtension.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(pathExtension)"
            if takenNames.contains(candidate) == false {
                return candidate
            }
            counter += 1
        }
    }

    /// `nil` while the list is as it opened, so a save that leaves the
    /// attachments alone never depends on them still matching the entry.
    private func attachmentPayloads() -> [EntryAttachmentPayload]? {
        guard attachments != originalSnapshot.attachments else { return nil }
        return attachments.map { attachment in
            switch attachment.source {
            case .existing(let stored):
                .existing(name: stored.name, ref: stored.ref)
            case .new(let data):
                .new(name: attachment.name, data: data)
            }
        }
    }

    func addAdditionalURL() {
        additionalURLs.append(AdditionalURL(key: nextFreeAdditionalURLKey()))
    }

    func removeAdditionalURL(id: UUID) {
        additionalURLs.removeAll(where: { $0.id == id })
    }

    /// Numbered from 1 like KeePass2Android. Keep protected names out of URL rows.
    private func nextFreeAdditionalURLKey() -> String {
        let takenKeys = Set(additionalURLs.map(\.key))
            .union(customFields.map { $0.key.trimmingCharacters(in: .whitespacesAndNewlines) })
            .union(originalProtectedStringKeys)
        var index = 1
        while takenKeys.contains(Self.additionalURLKeyPrefix + String(index)) { index += 1 }
        return Self.additionalURLKeyPrefix + String(index)
    }

    func moveCustomFields(from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, source.allSatisfy(customFields.indices.contains),
              (0...customFields.count).contains(destination) else { return }
        let fields = source.map { customFields[$0] }
        let insertionIndex = destination - source.count { $0 < destination }
        for index in source.reversed() { customFields.remove(at: index) }
        customFields.insert(contentsOf: fields, at: insertionIndex)
    }

    func moveCustomField(id: UUID, offset: Int) {
        guard let source = customFields.firstIndex(where: { $0.id == id }),
              customFields.indices.contains(source + offset) else { return }
        moveCustomField(id: id, to: customFields[source + offset].id)
    }

    func moveCustomField(id: UUID, to targetID: UUID) {
        guard let source = customFields.firstIndex(where: { $0.id == id }),
              let target = customFields.firstIndex(where: { $0.id == targetID }),
              source != target else { return }
        let field = customFields.remove(at: source)
        customFields.insert(field, at: target)
    }

    func addCustomField() {
        customFields.append(CustomField())
    }

    /// Swaps the previous template's placeholders for `newTemplate`'s fields. A row the user
    /// filled in or renamed stays, and a field whose name is already in use is not added twice.
    func applyTemplate(_ newTemplate: EntryTemplate) {
        guard offersTemplates, newTemplate != template else { return }
        customFields.removeAll(where: isTemplatePlaceholder)
        templateFieldKeys = templateFieldKeys.filter { id, _ in customFields.contains { $0.id == id } }
        let usedKeys = Set(customFields.map { $0.key.trimmingCharacters(in: .whitespacesAndNewlines) })
        for field in newTemplate.fields where usedKeys.contains(field.key) == false {
            let row = CustomField(key: field.key, isProtected: field.isProtected)
            templateFieldKeys[row.id] = field.key
            customFields.append(row)
        }
        template = newTemplate
    }

    /// The form hides the login fields for a template without them, but never one holding a value.
    var showsLoginFields: Bool {
        template.hidesLoginFields == false
            || username.isEmpty == false
            || password.isEmpty == false
            || url.isEmpty == false
            || Self.written(additionalURLs).isEmpty == false
            || hasTOTPSecret
    }

    private func isTemplatePlaceholder(_ field: CustomField) -> Bool {
        field.value.isEmpty && templateFieldKeys[field.id] == field.key
    }

    /// The rows a save writes: not a blank row, and not an unfilled template placeholder.
    private var writableCustomFields: [CustomField] {
        customFields.filter { isTemplatePlaceholder($0) == false }
    }

    func removeCustomField(id: UUID) {
        customFields.removeAll(where: { $0.id == id })
    }

    /// Why the form cannot be saved as it stands, or nil when nothing blocks
    /// it. Whether there is anything to save is `isDirty`'s question.
    var saveBlockedMessage: String? {
        unsupportedTOTPDigitsMessage ?? customFields.lazy.compactMap(customFieldValidationMessage(for:)).first
    }

    /// The lock prompt's message. Its Save and Lock is disabled while the
    /// form is blocked, so the message has to say why.
    var saveBeforeLockMessage: String {
        let unsaved = String(localized: "Your entry changes haven't been saved to this database yet.")
        guard let reason = saveBlockedMessage else { return unsaved }
        return unsaved + "\n\n" + String(localized: "To save them, first fix this: \(reason)")
    }

    /// Why `field` cannot be saved as it stands, or nil when it can. A row
    /// left entirely blank is not an error: it is simply not written.
    func customFieldValidationMessage(for field: CustomField) -> String? {
        let key = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.isEmpty == false else {
            return field.value.isEmpty ? nil : String(localized: "Enter a name for this field.")
        }
        if isReservedCustomFieldKey(key) {
            return String(localized: "This name is reserved for a built-in field.")
        }
        let isDuplicate = customFields.contains {
            $0.id != field.id && $0.key.trimmingCharacters(in: .whitespacesAndNewlines) == key
        } || Self.written(additionalURLs).contains { $0.key == key }
        return isDuplicate ? String(localized: "Another field already uses this name.") : nil
    }

    func customFieldAccessibilityIdentifier(for field: CustomField, fallbackIndex: Int) -> String {
        let trimmedKey = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            return "entry-edit.custom-field.row.\(fallbackIndex)"
        }

        let normalizedKey = trimmedKey.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "/", with: "-")
        return "entry-edit.custom-field.row.\(normalizedKey)"
    }

    private var currentSnapshot: Snapshot {
        Snapshot(
            title: title,
            username: username,
            password: password,
            url: url,
            additionalURLs: Self.written(additionalURLs),
            notes: notes,
            // The pending token counts: typing a tag and saving without
            // committing it must read as a change, and must save the tag.
            tags: normalizedTags(),
            // A row the user added but left untouched is not an edit: it
            // writes nothing, so it must not arm Cancel's discard prompt or
            // let Save append a history version that changes nothing.
            customFields: writableCustomFields.filter {
                $0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || $0.value.isEmpty == false
            },
            totpSecret: totpSecret,
            totpPeriod: totpPeriod,
            totpDigits: totpDigits,
            totpAlgorithm: totpAlgorithm,
            enrolledOTPAuthURI: enrolledOTPAuthURI,
            expiry: expires ? expiryDate : nil,
            attachments: attachments
        )
    }

    private static func date(months: Int, after date: Date) -> Date {
        Calendar.current.date(byAdding: .month, value: months, to: date) ?? date
    }

    private func isReservedCustomFieldKey(_ key: String) -> Bool {
        Self.reservedCustomFieldKeys.contains(key)
            || key.hasPrefix("TimeOtp-")
            || key == keeOTPSource?.fieldName
            || preservedCustomFields[key] != nil
            || (Self.keeOTPCandidateKeys.contains(key) && seededCustomFieldKeys.contains(key) == false)
    }

    private func orderedCustomFieldNames() -> [String] {
        var names = writableCustomFields.map { $0.key.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isReservedCustomFieldKey($0) }.makeIterator()
        let ordered = originalCustomFieldOrder.compactMap { key in
            seededCustomFieldKeys.contains(key) ? names.next() : key
        }
        return ordered + Array(names)
    }

    /// Reserved keys are skipped here as well as refused by `canSave`: one that
    /// slipped through would serialize a second `<String>` under the same key.
    private func mergedCustomFields() -> [String: String] {
        var merged = preservedCustomFields
        for field in writableCustomFields {
            let key = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard key.isEmpty == false, isReservedCustomFieldKey(key) == false else { continue }
            merged[key] = field.value
        }
        for additionalURL in Self.written(additionalURLs) {
            merged[additionalURL.key] = additionalURL.value
        }
        return merged
    }

    private func protectedCustomFieldKeys() -> Set<String> {
        let merged = mergedCustomFields()
        let preserved = originalProtectedStringKeys.intersection(preservedCustomFields.keys)
        return preserved.union(writableCustomFields.filter(\.isProtected).compactMap {
            let key = $0.key.trimmingCharacters(in: .whitespacesAndNewlines)
            return merged[key] == nil ? nil : key
        })
    }

    /// The committed pills plus whatever is still being typed, so an
    /// uncommitted token is never silently dropped by saving.
    private func normalizedTags() -> [String] {
        TagNormalizer.tags(from: tags + [pendingTagText])
    }

    /// Whether the form holds a one-time-code secret. Whitespace is not a
    /// secret anyone types, but a stored KeePass UTF-8 secret can consist of
    /// it, so one the user has not touched still counts.
    var hasTOTPSecret: Bool {
        totpSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || (totpSecret.isEmpty == false && totpSecret == originalSnapshot.totpSecret)
    }

    private func normalizedTOTPConfiguration() -> EntryDraftPayload.TOTPConfiguration? {
        guard hasTOTPSecret else { return nil }
        let trimmedSecret = totpSecret.trimmingCharacters(in: .whitespacesAndNewlines)

        // An enrolled link replaces the stored secret even when the text
        // reads the same: behind a hexadecimal or Base64 field it stands for
        // other bytes than it does as the link's Base32.
        let enrolledURI = payloadOTPAuthURI(currentSecret: trimmedSecret)
        let secretChanged = isEnrolledSecret(currentSecret: trimmedSecret)
            || trimmedSecret != originalSnapshot.totpSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        // A KeeOTP query the parser would reject on reload (non-canonical
        // secret, or a size outside its {6, 8} whitelist) must never be
        // written: revert to the original snapshot instead.
        if keeOTPSource != nil,
           (secretChanged && Base32.canonicalSecret(trimmedSecret) == nil)
               || [6, 8].contains(totpDigits) == false {
            return EntryDraftPayload.TOTPConfiguration(
                secret: originalSnapshot.totpSecret,
                decodedSecret: decodedTOTPSecret,
                keeOTPSource: keeOTPSource,
                period: originalSnapshot.totpPeriod,
                digits: originalSnapshot.totpDigits,
                algorithm: originalSnapshot.totpAlgorithm
            )
        }

        let settingsChanged = totpPeriod != originalSnapshot.totpPeriod
            || totpDigits != originalSnapshot.totpDigits
            || totpAlgorithm != originalSnapshot.totpAlgorithm
        let rewrittenSource = secretChanged || settingsChanged
            ? keeOTPSource?.rewriting(
                secret: secretChanged ? Base32.canonicalSecret(trimmedSecret) : nil,
                period: totpPeriod,
                digits: totpDigits,
                algorithm: totpAlgorithm
            )
            : keeOTPSource

        return EntryDraftPayload.TOTPConfiguration(
            secret: secretChanged ? trimmedSecret : originalSnapshot.totpSecret,
            decodedSecret: secretChanged ? nil : decodedTOTPSecret,
            keeOTPSource: rewrittenSource,
            period: totpPeriod,
            digits: totpDigits,
            algorithm: totpAlgorithm,
            otpauthURI: enrolledURI
        )
    }

    private func isEnrolledSecret(currentSecret: String) -> Bool {
        guard keeOTPSource == nil,
              let enrolledOTPAuthURI,
              let uri = try? OTPAuthURI(string: enrolledOTPAuthURI),
              let decoded = Base32.decode(currentSecret), !decoded.isEmpty,
              Base32.encode(decoded) == uri.secret else { return false }
        return true
    }

    /// Keep the verbatim URI only while all its settings still match the
    /// form. Losing the URI does not undo the secret replacement.
    private func payloadOTPAuthURI(currentSecret: String) -> String? {
        guard isEnrolledSecret(currentSecret: currentSecret),
              let enrolledOTPAuthURI,
              let uri = try? OTPAuthURI(string: enrolledOTPAuthURI),
              uri.period == totpPeriod,
              uri.digits == totpDigits,
              uri.algorithm == totpAlgorithm else { return nil }
        return enrolledOTPAuthURI
    }
}

extension EntryEditViewModel: Hashable {
    nonisolated static func == (lhs: EntryEditViewModel, rhs: EntryEditViewModel) -> Bool {
        lhs.id == rhs.id
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// `id` is a stable `UUID`, so identity-based `Identifiable` is sound; used by
/// `sheet(item:)` for the macOS New Entry command.
extension EntryEditViewModel: Identifiable {
}
