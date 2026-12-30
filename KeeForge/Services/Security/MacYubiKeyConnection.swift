#if os(macOS)
import Foundation
import IOKit.hid
import KDBXKit
import Synchronization
import YubiKit

/// A plugged-in YubiKey, asked through YubiKit over its OTP (keyboard)
/// interface, the only USB interface that answers HMAC-SHA1. Needs
/// `com.apple.security.device.usb` in the sandbox. One request at a time.
final class MacYubiKeyConnection: Sendable {
    static let shared = MacYubiKeyConnection(
        isConnected: { await isKeyConnected() },
        openConnection: { try await openFirstKey() }
    )

    /// What the key's status report says of a slot. It cannot tell
    /// challenge-response from another configuration.
    enum SlotStatus: Sendable, Equatable {
        case notSetUp
        case setUp(needsTouch: Bool)
    }

    private let isBusy = Mutex(false)
    private let isConnected: @Sendable () async -> Bool
    private let openConnection: @Sendable () async throws -> any OTPConnection

    init(
        isConnected: @escaping @Sendable () async -> Bool,
        openConnection: @escaping @Sendable () async throws -> any OTPConnection
    ) {
        self.isConnected = isConnected
        self.openConnection = openConnection
    }

    /// The plugged-in key's slot statuses; nil when no key answers, or while
    /// a challenge is in progress. Empty for firmware too old to report them.
    /// Asks for Input Monitoring like a challenge, but the key does not flash.
    func slotStatuses() async -> [HardwareKeyConfiguration.Slot: SlotStatus]? {
        guard await isConnected(), claim() else { return nil }
        defer { release() }
        guard let connection = try? await openConnection() else { return nil }
        let state = try? await YubiOTP.Session.makeSession(connection: connection).configState
        await connection.close(error: nil)
        guard let state else { return nil }

        var statuses: [HardwareKeyConfiguration.Slot: SlotStatus] = [:]
        for slot in [HardwareKeyConfiguration.Slot.one, .two] {
            guard let isConfigured = try? state.isConfigured(slot.yubiOTP) else { continue }
            let needsTouch = (try? state.isTouchTriggered(slot.yubiOTP)) ?? false
            statuses[slot] = isConfigured ? .setUp(needsTouch: needsTouch) : .notSetUp
        }
        return statuses
    }

    func response(to challenge: Data, slot: HardwareKeyConfiguration.Slot) async throws -> Data {
        guard claim() else { throw HardwareKeyError.communicationFailed }
        defer { release() }

        // The exchange runs outside this task: cancelling YubiKit's reader
        // would return before the key was told to stop waiting for a touch,
        // and the connection would close under that command.
        let cancellation = TouchCancellation()
        let exchange = Task { try await self.exchange(challenge, slot: slot, cancellation: cancellation) }
        var response = try await withTaskCancellationHandler {
            try await exchange.value
        } onCancel: {
            cancellation.cancel()
        }
        // The answer can arrive just as the request is cancelled; cancelling still wins.
        guard Task.isCancelled == false else {
            SecureWipe.wipe(&response)
            throw HardwareKeyError.cancelled
        }
        return response
    }

    private func exchange(
        _ challenge: Data,
        slot: HardwareKeyConfiguration.Slot,
        cancellation: TouchCancellation
    ) async throws -> Data {
        guard cancellation.isCancelled == false else { throw HardwareKeyError.cancelled }
        let connection = try await openConnection()
        let result: Result<Data, HardwareKeyError>
        do throws(YubiOTP.SessionError) {
            let session = try await YubiOTP.Session.makeSession(connection: connection)
            result = .success(try await Self.answer(from: session, to: challenge, slot: slot, cancellation: cancellation))
        } catch {
            result = .failure(HardwareKeyErrorMapper.error(from: error))
        }
        await connection.close(error: nil)

        // IOKit reports an unplugged key in several ways; YubiKit names one.
        if case .failure(.communicationFailed) = result, await isConnected() == false {
            throw HardwareKeyError.disconnected
        }
        return try result.get()
    }

    private static func answer(
        from session: YubiOTP.Session,
        to challenge: Data,
        slot: HardwareKeyConfiguration.Slot,
        cancellation: TouchCancellation
    ) async throws(YubiOTP.SessionError) -> Data {
        for try await status in await session.calculateHMACSHA1(challenge: challenge, in: slot.yubiOTP) {
            switch status {
            case .processing: break
            case .waitingForUser(let cancel): cancellation.keyIsWaiting(cancel: cancel)
            case .finished(let response): return response
            }
        }
        throw .cancelled(source: .here())
    }

    private func claim() -> Bool {
        isBusy.withLock { busy in
            guard busy == false else { return false }
            busy = true
            return true
        }
    }

    private func release() {
        isBusy.withLock { $0 = false }
    }
}

// MARK: - The plugged-in key

extension MacYubiKeyConnection {
    /// Whether a YubiKey with an OTP interface is plugged in; a FIDO-only key has none.
    private static func isKeyConnected() async -> Bool {
        (try? await HIDOTPConnection.availableDevices())?.isEmpty == false
    }

    private static func openFirstKey() async throws -> any OTPConnection {
        do throws(OTPConnectionError) {
            let devices = try await HIDOTPConnection.availableDevices()
            guard let device = devices.min(by: { $0.locationID < $1.locationID }) else {
                throw .noDevicesFound
            }
            return try await HIDOTPConnection(device: device)
        } catch {
            // A keyboard interface sits behind Input Monitoring. YubiKit reports
            // a refusal as any other failed open. This asks once and is a no-op
            // after the user has answered.
            if case .setupFailed = error,
               IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
                _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                throw HardwareKeyError.permissionDenied
            }
            throw HardwareKeyErrorMapper.error(from: error)
        }
    }
}

/// Carries a cancellation to the key once it waits for a touch. Until then the
/// exchange takes milliseconds, and its answer is dropped instead.
private final class TouchCancellation: Sendable {
    private struct State {
        var isCancelled = false
        var cancelTouch: (@Sendable () async -> Void)?
    }

    private let state = Mutex(State())

    var isCancelled: Bool { state.withLock { $0.isCancelled } }

    func cancel() {
        let cancelTouch = state.withLock { state in
            state.isCancelled = true
            return state.cancelTouch
        }
        if let cancelTouch { Task { await cancelTouch() } }
    }

    func keyIsWaiting(cancel: @escaping @Sendable () async -> Void) {
        let isCancelled = state.withLock { state in
            state.cancelTouch = cancel
            return state.isCancelled
        }
        if isCancelled { Task { await cancel() } }
    }
}
#endif
