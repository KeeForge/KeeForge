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

    static let symbolName = "icloud.and.arrow.down"

    /// Editing ends by itself; the other two need a fresh unlock.
    var needsUnlock: Bool { self != .editing }

    func message(provider: String) -> String {
        switch self {
        case .editing:
            String(localized: "A newer version is in \(provider). When you save, KeeForge will ask how to combine it with your changes.")
        case .hardwareKey:
            String(localized: "A newer version is in \(provider). Lock and unlock with your YubiKey to open it.")
        case .differentKey:
            String(localized: "The version in \(provider) uses a different master key. Lock this database, then unlock it with the new key.")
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
