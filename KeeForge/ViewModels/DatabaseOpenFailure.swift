import FileProvider
import Foundation
import LocalAuthentication
import KDBXKit
import KDBXXML
#if os(iOS)
import UIKit
#endif

struct DatabaseOpenDiagnostics: Equatable, Sendable {
    enum UnlockMethod: String, Sendable {
        case password
        case biometrics
    }

    let lines: [String]

    var details: String {
        guard lines.isEmpty == false else { return "" }
        return (["Diagnostics:"] + lines.map { "- \($0)" }).joined(separator: "\n")
    }

    @MainActor
    static func make(
        reference: DatabaseReference,
        unlockMethod: UnlockMethod,
        passwordSupplied: Bool,
        keyFileSupplied: Bool,
        failedAttemptsBeforeAttempt: Int,
        encryptedData: Data?,
        cloudSyncStatus: CloudSyncResolution.Status?
    ) -> DatabaseOpenDiagnostics {
        var lines = [
            "Unlock Method: \(unlockMethod.rawValue)",
            "Password Supplied: \(yesNo(passwordSupplied))",
            "Key File Supplied: \(yesNo(keyFileSupplied))",
            "Associated Key File Configured: \(yesNo(reference.hasAssociatedKeyFile))",
            "Failed Attempts Before Attempt: \(failedAttemptsBeforeAttempt)",
            "Database Source: \(reference.isCloudBacked ? "cloud" : "local")",
            "Database Read Only: \(yesNo(reference.isReadOnly))",
            "Hardware Key: \(hardwareKeyDescription(reference.hardwareKey))",
        ]

        if let metadata = reference.cloudSyncMetadata {
            lines.append("Cloud Provider: \(metadata.providerKind?.displayName ?? metadata.provider)")
            lines.append("Cloud Sync Status: \(cloudStatusDescription(cloudSyncStatus))")
            lines.append("Remote Revision Prefix: \(prefix(metadata.remoteRev))")
            lines.append("Remote Content Hash Prefix: \(prefix(metadata.remoteContentHash))")
            lines.append("Last Synced At: \(dateDescription(metadata.lastSyncedAt))")
        } else {
            lines.append("Cloud Provider: n/a")
            lines.append("Cloud Sync Status: n/a")
            lines.append("Remote Revision Prefix: n/a")
            lines.append("Remote Content Hash Prefix: n/a")
            lines.append("Last Synced At: n/a")
        }

        if let encryptedData {
            lines.append("Encrypted File Bytes: \(encryptedData.count)")
            lines.append("Encrypted File SHA-256 Prefix: \(String(FileDigest.sha256(encryptedData).hexString.prefix(16)))")
            lines.append("KDBX Header: \(headerSummary(for: encryptedData))")
        } else {
            lines.append("Encrypted File Bytes: unavailable")
            lines.append("Encrypted File SHA-256 Prefix: unavailable")
            lines.append("KDBX Header: unavailable")
        }

        lines.append("App Version: \(appVersion)")
        lines.append("Build: \(buildNumber)")
        #if os(iOS)
        lines.append("OS Version: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        #else
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("OS Version: macOS \(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)")
        #endif
        lines.append("Device Model: \(deviceModelIdentifier)")

        return DatabaseOpenDiagnostics(lines: lines)
    }

    private static func yesNo(_ value: Bool) -> String {
        value ? "yes" : "no"
    }

    private static func hardwareKeyDescription(_ hardwareKey: HardwareKeyConfiguration?) -> String {
        guard let hardwareKey else { return "none" }
        return "\(hardwareKey.transport.rawValue) slot \(hardwareKey.slot.rawValue)"
    }

    private static func prefix(_ value: String?) -> String {
        guard let value, value.isEmpty == false else { return "n/a" }
        return String(value.prefix(12))
    }

    private static func dateDescription(_ date: Date?) -> String {
        guard let date else { return "n/a" }
        return ISO8601DateFormatter().string(from: date)
    }

    private static func cloudStatusDescription(_ status: CloudSyncResolution.Status?) -> String {
        guard let status else { return "unavailable" }
        switch status {
        case .current:
            return "current"
        case .downloaded:
            return "downloaded"
        case .refreshSkipped:
            return "refresh_skipped"
        case .offlineCached:
            return "offline_cached"
        case .disconnectedCached:
            return "disconnected_cached"
        case .cachedWithError:
            return "cached_with_error"
        }
    }

    private static func headerSummary(for data: Data) -> String {
        do {
            let header = try KDBXContainer.readHeader(from: data)
            // KDBX 4 keeps the protected stream in the encrypted inner header.
            let protectedStream = header.formatVersion == .kdbx3_1
                ? protectedStreamDescription(header.innerStreamID)
                : "unavailable"
            return [
                "version=\(formatVersionDescription(header.formatVersion))",
                "cipher=\(cipherDescription(header.cipherID))",
                "compression=\(compressionDescription(header.compressionFlags))",
                "kdf=\(kdfDescription(header.keyDerivation))",
                "protectedStream=\(protectedStream)",
            ].joined(separator: ", ")
        } catch {
            return "unavailable (\(DatabaseOpenFailure.sanitized(error.localizedDescription)))"
        }
    }

    private static func formatVersionDescription(_ version: KDBXContainer.FileVersion) -> String {
        switch version {
        case .kdbx3_1:
            return "KDBX 3.1"
        case .kdbx4(let minor):
            return "KDBX 4.\(minor)"
        }
    }

    private static func cipherDescription(_ cipherID: Data) -> String {
        KDBXOuterCipher(uuid: cipherID)?.displayName ?? "unknown"
    }

    private static func compressionDescription(_ compressionFlags: UInt32) -> String {
        switch compressionFlags {
        case 0:
            return "none"
        case 1:
            return "gzip"
        default:
            return "unknown(\(compressionFlags))"
        }
    }

    private static func kdfDescription(_ keyDerivation: KDBXKeyDerivation?) -> String {
        switch keyDerivation {
        case .aesKDF(let rounds, _)?:
            "AES-KDF rounds=\(rounds)"
        case .argon2(let parameters)?:
            "\(parameters.variant == .id ? "Argon2id" : "Argon2d") iterations=\(parameters.iterations) memoryBytes=\(parameters.memoryBytes) parallelism=\(parameters.parallelism) version=\(parameters.version)"
        case nil:
            "unknown"
        }
    }

    private static func protectedStreamDescription(_ streamID: UInt32) -> String {
        switch streamID {
        case KDBXInnerStream.Algorithm.unprotected.rawValue:
            return "none(0)"
        case KDBXInnerStream.Algorithm.arcFourVariant.rawValue:
            return "ArcFourVariant(1)"
        case KDBXInnerStream.Algorithm.salsa20.rawValue:
            return "Salsa20(2)"
        case KDBXInnerStream.Algorithm.chaCha20.rawValue:
            return "ChaCha20(3)"
        default:
            return "unknown(\(streamID))"
        }
    }

    @MainActor
    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }

    @MainActor
    private static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    }

    private static var deviceModelIdentifier: String {
        var systemInfo = utsname()
        uname(&systemInfo)

        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.compactMap { child -> String? in
            guard let value = child.value as? Int8, value != 0 else { return nil }
            return String(UnicodeScalar(UInt8(value)))
        }.joined()

        return identifier.isEmpty ? "unknown" : identifier
    }
}

struct DatabaseOpenFailure: Equatable, Sendable {
    enum Category: String, Sendable {
        case authentication
        case biometric
        case fileAccess = "file_access"
        case cloud
        case unsupportedFormat = "unsupported_format"
        case hardwareKey = "hardware_key"
        case unexpected
    }

    /// Whether a YubiKey could explain a credentials failure, which decides
    /// what the invalid-credentials summary suggests.
    enum HardwareKeyContext: Sendable {
        /// This platform cannot use one, so suggesting it would mislead.
        case unavailable
        /// The database has none configured, but this device could use one.
        case available
        case configured
    }

    let title: String
    let summary: String
    let technicalDetails: String
    let errorCode: String
    let category: Category
    let countsTowardFailedAttempts: Bool
    let canChooseDifferentFile: Bool
    var diagnostics: DatabaseOpenDiagnostics? = nil

    var isAuthenticationFailure: Bool {
        category == .authentication
    }

    var canRetryUnlock: Bool {
        isAuthenticationFailure || category == .biometric || category == .hardwareKey || errorCode.hasPrefix("key_file.")
    }

    /// A saved key that could not be read fails the same way again, so a
    /// retry goes to the master password instead.
    var canRetryQuickUnlock: Bool {
        errorCode != Self.storedKeyUnavailableErrorCode
    }

    private static let storedKeyUnavailableErrorCode = "biometric.stored_key_unavailable"

    var privacyNote: String {
        String(localized: "Database contents, passwords, key files, and raw vault files are never included. Visible diagnostics may include app/device metadata and short file hash prefixes.")
    }

    var reportDetails: String {
        var components = [
            "Title: \(title)",
            "Summary: \(summary)",
            "Technical Details: \(technicalDetails)",
        ]

        if let diagnostics {
            components.append(diagnostics.details)
        }

        return components.joined(separator: "\n")
    }

    var copyableDetails: String {
        var components = [
            """
            \(title)

            \(summary)

            Error Code: \(errorCode)
            Category: \(category.rawValue)
            Technical Details: \(technicalDetails)
            """,
        ]

        if let diagnostics {
            components.append(diagnostics.details)
        }

        components.append("Privacy: \(privacyNote)")

        return components.joined(separator: "\n\n")
    }

    static func classify(
        _ error: Error,
        isCloudBacked: Bool,
        hardwareKeyContext: HardwareKeyContext = .unavailable,
        diagnostics: DatabaseOpenDiagnostics? = nil
    ) -> DatabaseOpenFailure {
        if case DatabaseListStore.LocalDatabaseFileError.databaseInTrash = error {
            #if os(macOS)
            let title = String(localized: "Database Is in the Trash")
            let summary = String(localized: "The database file is in the Trash — it may have been deleted or replaced by a newer copy. Restore it from the Trash in Finder, or choose the current file with Locate Database File.")
            #else
            let title = String(localized: "Database Is in Recently Deleted")
            let summary = String(localized: "The database file was moved to Recently Deleted in the Files app — it may have been deleted, or replaced by a newer copy. Restore it in Files, or choose the current file with Locate Database File.")
            #endif
            return DatabaseOpenFailure(
                title: title,
                summary: summary,
                technicalDetails: technicalDetails(for: error),
                errorCode: "file.in_recently_deleted",
                category: .fileAccess,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true,
                diagnostics: diagnostics
            )
        }

        if error is CoordinatedFileReader.TimeoutError {
            return DatabaseOpenFailure(
                title: String(localized: "Database Server Unavailable"),
                summary: String(localized: "The database file did not respond. Check that the server is reachable or connect to its network or VPN, then try again."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "file.read_timeout",
                category: .fileAccess,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true,
                diagnostics: diagnostics
            )
        }

        if let cloudError = error as? CloudProviderError {
            return fromCloudError(cloudError).attaching(diagnostics)
        }

        if let keyFileError = error as? KDBXKeyFile.KeyFileError {
            return fromKeyFileError(keyFileError).attaching(diagnostics)
        }

        if let hardwareKeyError = error as? HardwareKeyError {
            return fromHardwareKeyError(hardwareKeyError).attaching(diagnostics)
        }

        if let cryptoError = error as? KDBXCrypto.CryptoError {
            return fromCryptoError(cryptoError, hardwareKeyContext: hardwareKeyContext).attaching(diagnostics)
        }

        if let parseError = error as? KDBXContainer.ParseError {
            return fromParseError(parseError, hardwareKeyContext: hardwareKeyContext).attaching(diagnostics)
        }

        if error is KDBXDocument.ReadError {
            return parseFailed(error).attaching(diagnostics)
        }

        if let biometricFailure = fromBiometricError(error) {
            return biometricFailure.attaching(diagnostics)
        }

        if error is KeychainService.KeychainError {
            return storedKeyUnavailable(error).attaching(diagnostics)
        }

        if let cocoaFailure = fromCocoaError(error) {
            return cocoaFailure.attaching(diagnostics)
        }

        return DatabaseOpenFailure(
            title: isCloudBacked ? String(localized: "Couldn't Open Cloud Database") : String(localized: "Couldn't Open Database"),
            summary: String(localized: "KeeForge hit an unexpected problem while opening this database."),
            technicalDetails: technicalDetails(for: error),
            errorCode: isCloudBacked ? "cloud.unexpected" : "open.unexpected",
            category: isCloudBacked ? .cloud : .unexpected,
            countsTowardFailedAttempts: false,
            canChooseDifferentFile: !isCloudBacked,
            diagnostics: diagnostics
        )
    }

    private func attaching(_ diagnostics: DatabaseOpenDiagnostics?) -> DatabaseOpenFailure {
        var copy = self
        copy.diagnostics = diagnostics
        return copy
    }

    private static func fromKeyFileError(_ error: KDBXKeyFile.KeyFileError) -> DatabaseOpenFailure {
        let errorCode: String
        switch error {
        case .emptyKeyFile:
            errorCode = "key_file.empty"
        case .xmlKeyDataInvalid:
            errorCode = "key_file.invalid_xml_data"
        case .xmlHashMismatch:
            errorCode = "key_file.hash_mismatch"
        case .xmlVersionUnsupported:
            errorCode = "key_file.unsupported_version"
        }

        return DatabaseOpenFailure(
            title: String(localized: "Couldn't Open Database"),
            summary: error.localizedDescription,
            technicalDetails: technicalDetails(for: error),
            errorCode: errorCode,
            category: .fileAccess,
            countsTowardFailedAttempts: false,
            canChooseDifferentFile: false
        )
    }

    private static func invalidCredentials(
        _ error: Error,
        hardwareKeyContext: HardwareKeyContext
    ) -> DatabaseOpenFailure {
        let summary = switch hardwareKeyContext {
        case .unavailable:
            String(localized: "The password or key file didn't unlock this database. If you're sure they are correct, the file may be corrupted.")
        case .available:
            String(localized: "The password or key file didn't unlock this database. If it also needs a YubiKey, choose it under Hardware Key and try again. Otherwise the file may be corrupted.")
        case .configured:
            String(localized: "The password, key file, or YubiKey didn't unlock this database. Check that the YubiKey and its slot are the ones this database uses.")
        }
        return DatabaseOpenFailure(
            title: String(localized: "Couldn't Unlock Database"),
            summary: summary,
            technicalDetails: technicalDetails(for: error),
            errorCode: "auth.invalid_credentials",
            category: .authentication,
            countsTowardFailedAttempts: true,
            canChooseDifferentFile: false
        )
    }

    /// `error` for a screen that is not an unlock: a YubiKey failure reads as it does there.
    static func message(for error: Error) -> String {
        guard let hardwareKeyError = error as? HardwareKeyError, hardwareKeyError != .challengeChanged else {
            return error.localizedDescription
        }
        return fromHardwareKeyError(hardwareKeyError).summary
    }

    private static func fromHardwareKeyError(_ error: HardwareKeyError) -> DatabaseOpenFailure {
        let title: String
        let summary: String
        let code: String
        switch error {
        case .cancelled:
            title = String(localized: "YubiKey Not Read")
            summary = String(localized: "The YubiKey request was cancelled. Try again when your YubiKey is ready.")
            code = "cancelled"
        case .unavailable:
            title = String(localized: "YubiKey Unavailable")
            summary = String(localized: "This device can't reach a YubiKey the way this database is set up. Choose a different connection under Hardware Key.")
            code = "unavailable"
        case .unsupportedDatabase:
            title = String(localized: "YubiKey Not Supported for This Database")
            summary = String(localized: "This database has no challenge a YubiKey can answer. Turn off Hardware Key to open this database.")
            code = "unsupported_database"
        case .slotNotConfigured:
            title = String(localized: "YubiKey Slot Not Set Up")
            summary = String(localized: "The selected YubiKey slot isn't set up for challenge-response. Choose the other slot under Hardware Key.")
            code = "slot_not_configured"
        case .notConnected:
            title = String(localized: "No YubiKey Found")
            summary = String(localized: "Plug in your YubiKey and try again. A security key without the OTP application can't answer challenge-response.")
            code = "not_connected"
        case .permissionDenied:
            title = String(localized: "YubiKey Access Not Allowed")
            summary = String(localized: "Allow KeeForge under Input Monitoring in System Settings > Privacy & Security, then try again.")
            code = "permission_denied"
        case .timedOut:
            title = String(localized: "YubiKey Timed Out")
            summary = String(localized: "The YubiKey didn't respond in time. Try again, and touch the key when it flashes.")
            code = "timed_out"
        case .disconnected:
            title = String(localized: "YubiKey Disconnected")
            summary = String(localized: "The YubiKey was removed before it answered. Keep it in place until the database opens.")
            code = "disconnected"
        case .communicationFailed, .challengeChanged:
            title = String(localized: "YubiKey Not Read")
            summary = String(localized: "KeeForge couldn't talk to the YubiKey. Try again.")
            code = "communication_failed"
        }
        return DatabaseOpenFailure(
            title: title,
            summary: summary,
            technicalDetails: technicalDetails(for: error),
            errorCode: "hardware_key.\(code)",
            category: .hardwareKey,
            countsTowardFailedAttempts: false,
            canChooseDifferentFile: false
        )
    }

    private static func fromCryptoError(
        _ error: KDBXCrypto.CryptoError,
        hardwareKeyContext: HardwareKeyContext
    ) -> DatabaseOpenFailure {
        switch error {
        case .invalidKey, .decryptionFailed, .hmacMismatch:
            return invalidCredentials(error, hardwareKeyContext: hardwareKeyContext)
        case .unsupportedCipher:
            return DatabaseOpenFailure(
                title: String(localized: "Unsupported Database Format"),
                summary: String(localized: "This database uses an encryption format that KeeForge does not support yet."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "format.unsupported_cipher",
                category: .unsupportedFormat,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        case .unsupportedKDF:
            return DatabaseOpenFailure(
                title: String(localized: "Unsupported Database Format"),
                summary: String(localized: "This database uses a key-derivation format that KeeForge does not support yet."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "format.unsupported_kdf",
                category: .unsupportedFormat,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        case .encryptionFailed, .compressionFailed, .decompressionFailed:
            return DatabaseOpenFailure(
                title: String(localized: "Couldn't Open Database"),
                summary: String(localized: "KeeForge hit an unexpected problem while processing this database."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "open.crypto_failed",
                category: .unexpected,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        }
    }

    private static func fromParseError(
        _ error: KDBXContainer.ParseError,
        hardwareKeyContext: HardwareKeyContext
    ) -> DatabaseOpenFailure {
        switch error {
        case .invalidBlockHMAC, .invalidStreamStartBytes:
            return invalidCredentials(error, hardwareKeyContext: hardwareKeyContext)
        case .unsupportedVersion:
            return DatabaseOpenFailure(
                title: String(localized: "Unsupported Database Format"),
                summary: String(localized: "This database uses a KeePass format that KeeForge does not support yet."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "format.unsupported_version",
                category: .unsupportedFormat,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        case .unsupportedProtectedFieldStream:
            return DatabaseOpenFailure(
                title: String(localized: "Unsupported Database Format"),
                summary: String(localized: "This database uses a protected-field format that KeeForge does not support yet."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "format.unsupported_protected_stream",
                category: .unsupportedFormat,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        case .invalidSignature:
            return DatabaseOpenFailure(
                title: String(localized: "Not a KeePass Database"),
                summary: String(localized: "KeeForge couldn't recognize this file as a valid KDBX database."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "format.invalid_signature",
                category: .unsupportedFormat,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        case .kdfResourceLimitExceeded:
            return DatabaseOpenFailure(
                title: String(localized: "Key Derivation Settings Too Demanding"),
                summary: String(localized: "This database's Argon2 settings require more memory or processing than this device can safely run. Lower the Argon2 settings in a desktop KeePass app and save the database, then try opening it again."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "open.kdf_resource_limit",
                category: .unsupportedFormat,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        default:
            return parseFailed(error)
        }
    }

    private static func parseFailed(_ error: Error) -> DatabaseOpenFailure {
        DatabaseOpenFailure(
            title: String(localized: "Couldn't Open Database"),
            summary: String(localized: "KeeForge couldn't finish reading this database file."),
            technicalDetails: technicalDetails(for: error),
            errorCode: "open.parse_failed",
            category: .unexpected,
            countsTowardFailedAttempts: false,
            canChooseDifferentFile: true
        )
    }

    private static func fromCloudError(_ error: CloudProviderError) -> DatabaseOpenFailure {
        switch error {
        case .notAuthenticated:
            return DatabaseOpenFailure(
                title: String(localized: "Reconnect Cloud Account"),
                summary: String(localized: "KeeForge needs you to reconnect this cloud account before it can open the database."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.not_authenticated",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .networkUnavailable:
            return DatabaseOpenFailure(
                title: String(localized: "Network Unavailable"),
                summary: String(localized: "KeeForge couldn't reach the cloud provider. Try again when your connection is back."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.network_unavailable",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .fileNotFound:
            return DatabaseOpenFailure(
                title: String(localized: "Cloud Database Unavailable"),
                summary: String(localized: "KeeForge couldn't find this cloud database. It may have moved, been deleted, or the account may need to reconnect."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.file_not_found",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .authenticationCancelled:
            return DatabaseOpenFailure(
                title: String(localized: "Cloud Sign-In Cancelled"),
                summary: String(localized: "The cloud sign-in flow was cancelled before KeeForge could open the database."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.authentication_cancelled",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .invalidConfiguration:
            return DatabaseOpenFailure(
                title: String(localized: "Cloud Sync Not Configured"),
                summary: String(localized: "This build of KeeForge is missing the cloud sync configuration it needs to open that database."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.invalid_configuration",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .writeScopeRequired:
            return DatabaseOpenFailure(
                title: String(localized: "Reconnect Cloud Account"),
                summary: String(localized: "KeeForge needs refreshed cloud access before it can continue with this database."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.write_scope_required",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .driveRevisionHistoryUnavailable:
            return DatabaseOpenFailure(
                title: String(localized: "Couldn't Open Cloud Database"),
                summary: CloudProviderError.message(for: error),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.drive_revision_history_unavailable",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .rateLimited, .serviceUnavailable:
            return DatabaseOpenFailure(
                title: String(localized: "Cloud Service Unavailable"),
                summary: String(localized: "The cloud service is busy or temporarily unavailable. Try again in a moment."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.service_unavailable",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        case .conflict, .insufficientSpace, .permissionDenied, .invalidName, .unknown:
            return DatabaseOpenFailure(
                title: String(localized: "Couldn't Open Cloud Database"),
                summary: String(localized: "KeeForge hit an unexpected cloud-sync problem while opening this database."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "cloud.unexpected",
                category: .cloud,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: false
            )
        }
    }

    private static func fromBiometricError(_ error: Error) -> DatabaseOpenFailure? {
        let nsError = error as NSError
        guard nsError.domain == LAError.errorDomain,
              let code = LAError.Code(rawValue: nsError.code) else {
            return nil
        }

        let summary: String
        let errorCode: String

        switch code {
        case .authenticationFailed:
            #if os(macOS)
            summary = String(localized: "Touch ID or Apple Watch didn't verify, so KeeForge could not continue unlocking.")
            #else
            summary = String(localized: "Face ID or Touch ID didn't verify, so KeeForge could not continue unlocking.")
            #endif
            errorCode = "biometric.authentication_failed"
        case .biometryNotAvailable, .biometryNotEnrolled, .biometryLockout, .companionNotAvailable:
            #if os(macOS)
            summary = String(localized: "Touch ID and Apple Watch aren't available right now. You can still use your password and key file.")
            #else
            summary = String(localized: "Biometric unlock isn't available right now. You can still use your password and key file.")
            #endif
            errorCode = "biometric.unavailable"
        default:
            summary = String(localized: "KeeForge couldn't finish the biometric unlock flow.")
            errorCode = "biometric.unexpected"
        }

        return DatabaseOpenFailure(
            title: String(localized: "Biometric Unlock Failed"),
            summary: summary,
            technicalDetails: technicalDetails(for: error),
            errorCode: errorCode,
            category: .biometric,
            countsTowardFailedAttempts: false,
            canChooseDifferentFile: false
        )
    }

    /// The stored quick-unlock key could not be read after authentication
    /// succeeded, e.g. because enrolled fingerprints or Face ID changed and
    /// `.biometryCurrentSet` no longer matches. The next password unlock
    /// writes a fresh item, so the master password is the recovery path.
    private static func storedKeyUnavailable(_ error: Error) -> DatabaseOpenFailure {
        #if os(macOS)
        let summary = String(localized: "KeeForge couldn't use the key saved for Touch ID or Apple Watch unlock, for example because the enrolled fingerprints changed. Unlock with your master password and key file, and KeeForge will save a new one.")
        #else
        let summary = String(localized: "KeeForge couldn't use the key saved for Face ID or Touch ID unlock, for example because the enrolled face or fingerprints changed. Unlock with your master password and key file, and KeeForge will save a new one.")
        #endif
        return DatabaseOpenFailure(
            title: String(localized: "Saved Unlock Key Unavailable"),
            summary: summary,
            technicalDetails: technicalDetails(for: error),
            errorCode: storedKeyUnavailableErrorCode,
            category: .biometric,
            countsTowardFailedAttempts: false,
            canChooseDifferentFile: false
        )
    }

    private static func fromCocoaError(_ error: Error) -> DatabaseOpenFailure? {
        let nsError = error as NSError
        guard nsError.domain == NSCocoaErrorDomain else {
            return nil
        }
        let code = CocoaError.Code(rawValue: nsError.code)

        switch code {
        case .fileReadNoSuchFile:
            return DatabaseOpenFailure(
                title: String(localized: "Database File Unavailable"),
                summary: String(localized: "KeeForge couldn't find the selected database file. It may have moved, been deleted, or the saved bookmark may need to be refreshed."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "file.not_found",
                category: .fileAccess,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        case .fileReadNoPermission:
            #if os(macOS)
            let summary = String(localized: "KeeForge no longer has permission to read this database file. Choose it again with Locate Database File to refresh access.")
            #else
            let summary = String(localized: "KeeForge no longer has permission to read this database file. Choose it again from the database list to refresh access.")
            #endif
            return DatabaseOpenFailure(
                title: String(localized: "Database Permission Needed"),
                summary: summary,
                technicalDetails: technicalDetails(for: error),
                errorCode: "file.permission_denied",
                category: .fileAccess,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        default:
            return DatabaseOpenFailure(
                title: String(localized: "Couldn't Access Database File"),
                summary: String(localized: "KeeForge couldn't access the selected database file."),
                technicalDetails: technicalDetails(for: error),
                errorCode: "file.read_failed",
                category: .fileAccess,
                countsTowardFailedAttempts: false,
                canChooseDifferentFile: true
            )
        }
    }

    private static func technicalDetails(for error: Error) -> String {
        let nsError = error as NSError
        guard hasExternalDescription(error) == false else { return "\(nsError.domain) (\(nsError.code))" }
        let sanitizedDescription = sanitized(error.localizedDescription)
        if sanitizedDescription.isEmpty {
            return "\(nsError.domain) (\(nsError.code))"
        }
        return "\(sanitizedDescription) [\(nsError.domain) \(nsError.code)]"
    }

    /// The system or a server words these errors, so their text varies by language and provider; the code identifies them.
    private static func hasExternalDescription(_ error: Error) -> Bool {
        if case CloudProviderError.unknown = error { return true }
        return [NSCocoaErrorDomain, NSFileProviderErrorDomain].contains((error as NSError).domain)
    }

    fileprivate static func sanitized(_ string: String) -> String {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return "" }

        let patterns = [
            #"file:\/\/[^\r\n]+"#,
            #"/(?:private|var|Users|Volumes|tmp)[^\r\n]*"#,
        ]

        let redacted = patterns.reduce(trimmed) { partialResult, pattern in
            partialResult.replacingOccurrences(
                of: pattern,
                with: "[redacted-path]",
                options: .regularExpression
            )
        }

        return redacted.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )
    }
}
