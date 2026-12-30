import CryptoKit
import Foundation
import KDBXKit

/// Answers a YubiKey HMAC-SHA1 challenge over the transport a database is
/// configured for, through YubiKit: NFC in the iOS app, and USB in the Mac app
/// and Mac AutoFill. The iOS AutoFill extension does not compile this file.
@MainActor
enum HardwareKeyService {
    static var availableTransports: [HardwareKeyConfiguration.Transport] {
        #if DEBUG
        if UITestYubiKey.secret != nil { return UITestYubiKey.transports }
        #endif
        #if os(iOS) && canImport(YubiKit)
        return NFCYubiKeyConnection.shared.availableTransports
        #elseif os(macOS)
        return [.usb]
        #else
        return []
        #endif
    }

    /// What to tell the user while the key is asked.
    static func prompt(for transport: HardwareKeyConfiguration.Transport) -> String {
        switch transport {
        case .nfc: String(localized: "Hold your YubiKey near the top of your device.")
        case .usb: String(localized: "Touch your YubiKey if it flashes.")
        }
    }

    static func response(
        to challenge: Data,
        using configuration: HardwareKeyConfiguration
    ) async throws -> Data {
        guard availableTransports.contains(configuration.transport) else {
            throw HardwareKeyError.unavailable
        }
        #if DEBUG
        if let secret = UITestYubiKey.secret { return UITestYubiKey.response(to: challenge, secret: secret) }
        #endif
        #if os(iOS) && canImport(YubiKit)
        return try await NFCYubiKeyConnection.shared.response(to: challenge, slot: configuration.slot)
        #elseif os(macOS)
        return try await MacYubiKeyConnection.shared.response(to: challenge, slot: configuration.slot)
        #else
        throw HardwareKeyError.unavailable
        #endif
    }
}

#if DEBUG
/// UI tests drive the YubiKey flows with an emulated key: with `-ui-testing`
/// and `UI_TEST_YUBIKEY_SECRET` (a test HMAC secret, never a real one), every
/// transport answers at once as a variable-length HMAC-SHA1 slot does.
private enum UITestYubiKey {
    static var secret: Data? {
        guard ProcessInfo.processInfo.arguments.contains("-ui-testing"),
              let secret = ProcessInfo.processInfo.environment["UI_TEST_YUBIKEY_SECRET"] else { return nil }
        return Data(secret.utf8)
    }

    static var transports: [HardwareKeyConfiguration.Transport] {
        #if os(macOS)
        [.usb]
        #else
        [.nfc]
        #endif
    }

    /// A variable-length slot drops trailing bytes equal to the last one.
    static func response(to challenge: Data, secret: Data) -> Data {
        var message = challenge
        if let last = message.last {
            while message.last == last { message.removeLast() }
        }
        return Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
    }
}
#endif

#if canImport(YubiKit)
import YubiKit

extension HardwareKeyConfiguration.Slot {
    var yubiOTP: YubiOTP.Slot { self == .one ? .one : .two }
}

enum HardwareKeyErrorMapper {
    static func error(from error: YubiOTP.SessionError) -> HardwareKeyError {
        switch error {
        case .cancelled: .cancelled
        case .timeout: .timedOut
        // The slot is empty, or set up for something else.
        case .commandRejected: .slotNotConfigured
        case .otpConnectionError(let error, _): Self.error(from: error)
        case .connectionError(let error, _): Self.error(from: error)
        // Over NFC a slot that needs a touch refuses instead of waiting for one.
        case .failedResponse(let response, _) where response.status == .conditionsNotSatisfied: .timedOut
        default: .communicationFailed
        }
    }

    static func error(from error: OTPConnectionError) -> HardwareKeyError {
        switch error {
        case .noDevicesFound: .notConnected
        case .connectionLost: .disconnected
        case .cancelled: .cancelled
        default: .communicationFailed
        }
    }

    static func error(from error: SmartCardConnectionError) -> HardwareKeyError {
        switch error {
        case .unsupported: .unavailable
        case .connectionLost: .disconnected
        case .cancelled, .cancelledByUser: .cancelled
        case .setupFailed(_, let underlying), .transmitFailed(_, let underlying): nfcError(underlying)
        default: .communicationFailed
        }
    }

    private static func nfcError(_ error: Error?) -> HardwareKeyError {
        #if os(iOS)
        switch (error as? NFCReaderError)?.code {
        case .readerSessionInvalidationErrorUserCanceled: return .cancelled
        case .readerSessionInvalidationErrorSessionTimeout: return .timedOut
        default: return .communicationFailed
        }
        #else
        return .communicationFailed
        #endif
    }
}
#endif

#if os(iOS) && canImport(YubiKit)
import CoreNFC

/// One challenge at a time, each in its own NFC scan.
@MainActor
private final class NFCYubiKeyConnection {
    static let shared = NFCYubiKeyConnection()

    /// The text the NFC sheet shows when a read fails.
    private struct ReadFailure: LocalizedError {
        var errorDescription: String? { String(localized: "The YubiKey couldn't be read.") }
    }

    private var isBusy = false

    var availableTransports: [HardwareKeyConfiguration.Transport] {
        NFCTagReaderSession.readingAvailable ? [.nfc] : []
    }

    func response(to challenge: Data, slot: HardwareKeyConfiguration.Slot) async throws -> Data {
        guard isBusy == false else { throw HardwareKeyError.communicationFailed }
        isBusy = true
        defer { isBusy = false }

        let connection: NFCSmartCardConnection
        do throws(SmartCardConnectionError) {
            connection = try await NFCSmartCardConnection(alertMessage: HardwareKeyService.prompt(for: .nfc))
        } catch {
            throw HardwareKeyErrorMapper.error(from: error)
        }

        let result = await withTaskCancellationHandler {
            await answer(over: connection, to: challenge, slot: slot)
        } onCancel: {
            Task { await connection.close(message: nil) }
        }
        // The answer can arrive just as the request is cancelled; cancelling still wins.
        guard Task.isCancelled == false else {
            await connection.close(message: nil)
            if case .success(var response) = result { SecureWipe.wipe(&response) }
            throw HardwareKeyError.cancelled
        }
        switch result {
        case .success: await connection.close(message: String(localized: "YubiKey read."))
        case .failure(.cancelled): await connection.close(message: nil)
        case .failure: await connection.close(error: ReadFailure())
        }
        return try result.get()
    }

    private func answer(
        over connection: NFCSmartCardConnection,
        to challenge: Data,
        slot: HardwareKeyConfiguration.Slot
    ) async -> Result<Data, HardwareKeyError> {
        do throws(YubiOTP.SessionError) {
            let session = try await YubiOTP.Session.makeSession(connection: connection)
            do throws(YubiOTP.SessionError) {
                return .success(try await session.calculateHMACSHA1(challenge: challenge, in: slot.yubiOTP).value)
            } catch .responseParseError {
                // An empty slot answers with no data.
                return .failure(.slotNotConfigured)
            }
        } catch {
            return .failure(HardwareKeyErrorMapper.error(from: error))
        }
    }
}
#endif
