import Foundation

/// Where a change of the shared cached copy came from.
enum CloudCacheChange: Sendable {
    /// AutoFill or a finished upload on this device.
    case thisDevice
    /// The foreground refresh, which reached the provider.
    case cloudDownload
}

/// Why a newer cloud copy cannot replace the open database by itself.
enum CloudUpdateHold: Equatable, Sendable {
    /// An editor is open or changes are unsaved.
    case editing
    /// The YubiKey answered the old copy's challenge.
    case hardwareKey
    /// The newer copy does not open with this session's master key.
    case differentKey
    /// The newer copy does not open here at all, such as a damaged file.
    case unreadable

    static let symbolName = "icloud.and.arrow.down"

    var needsUnlock: Bool { self == .hardwareKey || self == .differentKey }

    /// This session cannot open the copy, so trying the same bytes again is pointless.
    var isFinalForCopy: Bool { self == .differentKey || self == .unreadable }

    func title(provider: String) -> String {
        self == .differentKey
            ? String(localized: "New master key in \(provider)")
            : String(localized: "Newer version in \(provider)")
    }

    var detail: String {
        switch self {
        case .editing: String(localized: "When you save, KeeForge asks how to combine it with your changes.")
        case .hardwareKey: String(localized: "Lock and unlock with your YubiKey to open it.")
        case .differentKey: String(localized: "Lock and unlock with the new key to open it.")
        case .unreadable: String(localized: "KeeForge can't open it, so you still see the older version.")
        }
    }
}

struct WaitingCloudUpdate: Sendable {
    let hold: CloudUpdateHold
    let cacheSHA512: Data
    /// The open copy it would replace.
    let openTimeSHA512: Data?
}

struct AppliedCloudUpdate: Equatable, Sendable {
    let id = UUID()
    let date: Date
    /// The entry on screen is one the update changed.
    let changedShownEntry: Bool

    func message(provider: String) -> String {
        changedShownEntry
            ? String(localized: "This entry was updated from \(provider)")
            : String(localized: "Updated from \(provider)")
    }
}
