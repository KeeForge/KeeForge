#if os(iOS)
import UIKit

/// iOS pasteboard behavior.
///
/// Every copy expires automatically via `UIPasteboard`'s `.expirationDate`
/// option, unless the clear timeout is Never, and stays off Universal
/// Clipboard via `.localOnly`. On database
/// lock, `clearOwnedContents()` additionally scrubs a still-pending copy
/// early — otherwise a password copied just before locking would linger on
/// the pasteboard for the rest of its expiration window. The clear is
/// guarded by `changeCount` (mirroring the macOS branch below) so content
/// the user copied elsewhere afterwards is never clobbered.
///
/// The one lock that does *not* scrub is iOS backgrounding, because that is
/// when the user switches to another app to paste (see
/// `DatabaseViewModel.lock(manuallyTriggered:preservingClipboard:)`); the
/// expiration date bounds the copy there instead.
@MainActor
enum ClipboardService {
    struct Backend {
        var setString: @MainActor (String, [UIPasteboard.OptionsKey: Any]) -> Int
        var changeCount: @MainActor () -> Int
        var clear: @MainActor () -> Void

        static let system = Backend(
            setString: { string, options in
                let pasteboard = UIPasteboard.general
                pasteboard.setItems([[UIPasteboard.typeAutomatic: string]], options: options)
                return pasteboard.changeCount
            },
            changeCount: { UIPasteboard.general.changeCount },
            clear: { UIPasteboard.general.items = [] }
        )
    }

    static var backend: Backend = .system
    private static var ownedChangeCount: Int?

    static func copy(_ string: String) {
        let options = pasteboardOptions(for: SettingsService.clipboardTimeout)
        ownedChangeCount = backend.setString(string, options)
    }

    static func pasteboardOptions(
        for timeout: SettingsService.ClipboardTimeout,
        now: Date = Date()
    ) -> [UIPasteboard.OptionsKey: Any] {
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if let seconds = timeout.seconds {
            options[.expirationDate] = now.addingTimeInterval(seconds)
        }
        return options
    }

    /// Clears the pasteboard only if the most recent write is still ours
    /// (changeCount guard) so we never clobber something the user copied
    /// afterwards. Called on database lock; natural expiration also bumps
    /// `changeCount`, so an already-expired copy is left untouched here.
    static func clearOwnedContents() {
        defer { ownedChangeCount = nil }
        guard let ownedChangeCount else { return }

        if backend.changeCount() == ownedChangeCount {
            backend.clear()
        }
    }
}
#else
import AppKit

/// macOS pasteboard behavior.
///
/// `NSPasteboard` has no expiration or "local only" options, so the iOS
/// guarantees are approximated as closely as the platform allows:
/// - every copy is marked with `org.nspasteboard.ConcealedType` so clipboard
///   managers (Alfred, Maccy, Paste, ...) skip recording it;
/// - a timer clears the pasteboard after `SettingsService.clipboardTimeout`
///   (none for Never), guarded by `changeCount` so a later user copy is
///   never clobbered;
/// - `clearOwnedContents()` is invoked on database lock, with the same
///   `changeCount` guard. Every Mac lock trigger (screen lock, screensaver,
///   sleep, user switching, explicit lock) scrubs; the iOS
///   backgrounding exemption does not apply here, since none of those mean
///   the user is switching apps to paste — and macOS has no expiration or
///   Universal Clipboard exclusion to fall back on.
///
/// There is no macOS equivalent of iOS's `.localOnly` (Universal Clipboard
/// exclusion) — Settings documents this honest regression.
@MainActor
enum ClipboardService {
    struct Backend {
        var setString: @MainActor (String, NSPasteboard.PasteboardType) -> Int
        var changeCount: @MainActor () -> Int
        var clear: @MainActor () -> Void

        static let system = Backend(
            setString: { string, concealedType in
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(string, forType: .string)
                pasteboard.setString("", forType: concealedType)
                return pasteboard.changeCount
            },
            changeCount: { NSPasteboard.general.changeCount },
            clear: { NSPasteboard.general.clearContents() }
        )
    }

    /// De-facto standard type that tells clipboard managers not to store this
    /// pasteboard entry. See http://nspasteboard.org.
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static var backend: Backend = .system
    private static var pendingClear: Task<Void, Never>?
    private static var ownedChangeCount: Int?

    static var isClearScheduled: Bool {
        pendingClear != nil
    }

    static func copy(_ string: String) {
        ownedChangeCount = backend.setString(string, concealedType)
        scheduleClear(after: SettingsService.clipboardTimeout.seconds)
    }

    /// Clears the pasteboard only if the most recent write is still ours
    /// (changeCount guard) so we never clobber something the user copied
    /// afterwards. Called by the clear timer and on database lock.
    static func clearOwnedContents() {
        pendingClear?.cancel()
        pendingClear = nil

        defer { ownedChangeCount = nil }
        guard let ownedChangeCount else { return }

        if backend.changeCount() == ownedChangeCount {
            backend.clear()
        }
    }

    private static func scheduleClear(after seconds: TimeInterval?) {
        pendingClear?.cancel()
        pendingClear = nil
        guard let seconds else { return }
        pendingClear = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard Task.isCancelled == false else { return }
            clearOwnedContents()
        }
    }
}
#endif
