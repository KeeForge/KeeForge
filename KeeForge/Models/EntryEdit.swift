import Foundation
import KDBXXML

struct EntryDraftPayload: Codable, Sendable, Equatable {
    struct TOTPConfiguration: Codable, Sendable, Equatable {
        var secret: String
        var decodedSecret: Data?
        var keeOTPSource: KeeOTPSource?
        var period: Int
        var digits: Int
        var algorithm: TOTPAlgorithm
        /// Fresh-enrollment `otpauth://` URI to store verbatim in the `otp`
        /// field. Only set while its parsed values still match the other
        /// fields.
        var otpauthURI: String?

        init(
            secret: String,
            decodedSecret: Data? = nil,
            keeOTPSource: KeeOTPSource? = nil,
            period: Int = 30,
            digits: Int = 6,
            algorithm: TOTPAlgorithm = .sha1,
            otpauthURI: String? = nil
        ) {
            self.secret = secret
            self.decodedSecret = decodedSecret
            self.keeOTPSource = keeOTPSource
            self.period = period
            self.digits = digits
            self.algorithm = algorithm
            self.otpauthURI = otpauthURI
        }
    }

    var title: String
    var username: String
    /// Plaintext password exists only while the caller is building an edit payload.
    var password: String
    var url: String
    var notes: String
    var customFields: [String: String]
    /// nil preserves ordering for callers that do not edit custom fields.
    var customFieldOrder: [String]?
    /// nil preserves existing protection; otherwise this is the complete set
    /// for supplied custom fields. The diverted passkey PEM key also counts.
    var protectedCustomFieldKeys: Set<String>?
    /// Standard fields the entry marks protected. Adds to an updated entry's own flags, never clears one.
    var protectedStandardFields: Set<ProtectedStandardField>
    var tags: [String]
    var totpConfig: TOTPConfiguration?
    /// `nil` leaves the entry's stored expiration exactly as it is, so a
    /// payload rebuilt from an entry without the editor (the AutoFill URL
    /// addition) cannot clear or rewrite it.
    var expiry: EntryExpiry?
    var lastModificationTime: Date?
    /// The entry's attachments as the editor leaves them, in order. `nil`
    /// keeps an updated entry's attachments as they are and gives a new entry
    /// none, so callers that never show attachments cannot drop them.
    var attachments: [EntryAttachmentPayload]?

    init(
        title: String = "",
        username: String = "",
        password: String = "",
        url: String = "",
        notes: String = "",
        customFields: [String: String] = [:],
        customFieldOrder: [String]? = nil,
        protectedCustomFieldKeys: Set<String>? = nil,
        protectedStandardFields: Set<ProtectedStandardField> = [],
        tags: [String] = [],
        totpConfig: TOTPConfiguration? = nil,
        expiry: EntryExpiry? = nil,
        lastModificationTime: Date? = nil,
        attachments: [EntryAttachmentPayload]? = nil
    ) {
        self.title = title
        self.username = username
        self.password = password
        self.url = url
        self.notes = notes
        self.customFields = customFields
        self.customFieldOrder = customFieldOrder
        self.protectedCustomFieldKeys = protectedCustomFieldKeys
        self.protectedStandardFields = protectedStandardFields
        self.tags = tags
        self.totpConfig = totpConfig
        self.expiry = expiry
        self.lastModificationTime = lastModificationTime
        self.attachments = attachments
    }
}

/// When an entry expires, as the entry editor sets it.
enum EntryExpiry: Codable, Sendable, Equatable {
    case never
    case at(Date)
}

/// One attachment in `EntryDraftPayload.attachments`.
enum EntryAttachmentPayload: Codable, Sendable, Equatable {
    /// An attachment the entry already has, matched by name and pool ref.
    case existing(name: String, ref: Int)
    /// A file to store. Bytes the database already holds are reused.
    case new(name: String, data: Data)
}

/// Codable mirror of `KDBXDocument.InheritableBool`, so the package type
/// doesn't have to carry a serialization format for the pending-edit log.
enum InheritableBoolPayload: String, Codable, Sendable, Equatable {
    case inherit
    case enabled
    case disabled

    var modelValue: KDBXDocument.InheritableBool {
        switch self {
        case .inherit: return .inherit
        case .enabled: return .enabled
        case .disabled: return .disabled
        }
    }
}

/// The group editor's whole payload. Separate from the single-field
/// `setGroupIcon` / `setGroupSearchingEnabled` edits, which the row context
/// menus still use as shortcuts.
struct GroupDraftPayload: Codable, Sendable, Equatable {
    var name: String
    var tags: [String]
    var notes: String
    var iconID: Int
    var searchingEnabled: InheritableBoolPayload?

    init(
        name: String = "",
        tags: [String] = [],
        notes: String = "",
        iconID: Int = 48,
        searchingEnabled: InheritableBoolPayload? = nil
    ) {
        self.name = name
        self.tags = tags
        self.notes = notes
        self.iconID = iconID
        self.searchingEnabled = searchingEnabled
    }
}

/// Which icon an entry displays.
///
/// The two cases are the two things KDBX can store, and they are exclusive:
/// `<CustomIconUUID>` outranks `<IconID>` in every client, so picking a standard
/// icon has to clear the custom one rather than sit alongside it.
enum EntryIconSelection: Codable, Sendable, Equatable {
    case standard(iconID: Int)
    /// Addresses an image the database already carries in `Meta/CustomIcons`.
    /// Adding one is not modeled — that section is round-tripped verbatim.
    case custom(uuid: UUID)
}

enum EntryEdit: Codable, Sendable, Equatable {
    case createEntry(parentGroupID: UUID, draft: EntryDraftPayload)
    case createGroup(parentGroupID: UUID, name: String)
    case updateEntry(entryID: UUID, draft: EntryDraftPayload)
    case deleteEntry(entryID: UUID, sendToRecycleBin: Bool)
    case deleteGroup(groupID: UUID, sendToRecycleBin: Bool)
    case setGroupSearchingEnabled(groupID: UUID, value: InheritableBoolPayload)
    case setGroupIcon(groupID: UUID, iconID: Int)
    case setEntryIcon(entryID: UUID, icon: EntryIconSelection)
    /// Stores `imageData` in `Meta/CustomIcons` and points the entry at it.
    ///
    /// One edit rather than two because the halves are not independently
    /// useful: an icon nothing references is dead weight in the file, and a
    /// reference to an icon that was never stored renders as each client's own
    /// fallback. `iconUUID` is supplied by the caller so the edit stays a pure
    /// function of its input; an identical image already in the database is
    /// reused and the supplied UUID goes unused.
    case addEntryCustomIcon(entryID: UUID, iconUUID: UUID, imageData: Data)
    case renameCustomIcon(iconUUID: UUID, name: String)
    case deleteCustomIcon(iconUUID: UUID)
    case updateGroup(groupID: UUID, draft: GroupDraftPayload)
    /// Bring a stored `<History>` version back as the entry's current state.
    /// `historyIndex` addresses `KPEntry.history` in storage order, which KDBX
    /// does not fix — KeePass appends oldest-first, this app prepends. Callers
    /// must not pass a position from a sorted display list.
    case restoreEntryVersion(entryID: UUID, historyIndex: Int)
    /// Reparent into another group. A move stamps `<LocationChanged>` and
    /// leaves `<LastModificationTime>` alone, the same shape as recycling.
    case moveEntry(entryID: UUID, destinationGroupID: UUID)
    case moveGroup(groupID: UUID, destinationGroupID: UUID)
    /// Combines the source into the target by `EntryMerge`'s rules and recycles
    /// the source, in one edit so neither half can be saved alone.
    case mergeEntry(sourceID: UUID, targetID: UUID, takingFromSource: Set<EntryMergeField>)
    case restoreEntry(entryID: UUID, destinationGroupID: UUID)
    case restoreGroup(groupID: UUID, destinationGroupID: UUID)
}
