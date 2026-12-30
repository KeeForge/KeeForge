import Foundation
import KDBXKit
import LocalAuthentication

/// Form state for the Change Master Key screen (`../Views/DatabaseList/MasterKeyChangeView.swift`
/// on iOS, `KeeForgeMac/App/MacMasterKeySheet.swift` on Mac).
/// The rekey itself lives in `DatabaseViewModel.changeMasterKey`; the view injects
/// it (and the current-key-file loader) as closures so this model stays testable
/// without an unlocked session.
@MainActor @Observable
final class MasterKeyChangeViewModel {
    enum KeyFileChange: Equatable {
        case keepCurrent
        case replace
        case remove
    }

    typealias ChangeOperation = @MainActor (
        _ newPassword: String?,
        _ newKeyFileData: Data?,
        _ newKeyFileBookmarkData: Data?,
        _ newKeyFileFilename: String?,
        _ newHardwareKey: DatabaseViewModel.HardwareKeyChange
    ) async throws -> Void
    typealias CurrentKeyFileLoader = @MainActor () async -> (data: Data, filename: String)?

    var newPassword = "" {
        didSet { if newPassword != oldValue { clearDisplayedErrors() } }
    }
    var confirmPassword = "" {
        didSet { if confirmPassword != oldValue { clearDisplayedErrors() } }
    }
    /// The Mac sheet's Remove Master Password: the only way it saves with empty password fields.
    var removesPassword = false {
        didSet {
            guard removesPassword != oldValue else { return }
            if removesPassword {
                newPassword = ""
                confirmPassword = ""
            }
            clearDisplayedErrors()
        }
    }
    var validationError: String?
    var changeError: String?
    /// Set when the screen is dismissed so a change already past the biometric
    /// gate or the key-file load aborts instead of rekeying with cleared form
    /// state. The view resets it on every Save tap.
    var isCancelled = false
    private(set) var isWorking = false
    private(set) var completedWarning: String?
    private(set) var hasCompleted = false
    private(set) var isAuthenticating = false
    private(set) var keyFileChange: KeyFileChange = .keepCurrent
    private(set) var pickedKeyFileData: Data?
    private(set) var pickedKeyFileBookmarkData: Data?
    private(set) var pickedKeyFileFilename: String?

    /// The YubiKey the session unlocked with.
    let hardwareKey: HardwareKeyConfiguration?
    /// The YubiKey the database needs after the change, asked while it runs.
    var hardwareKeyChoice: HardwareKeyConfiguration? {
        didSet { if hardwareKeyChoice != oldValue { clearDisplayedErrors() } }
    }
    /// Every slot on each transport this device has, plus the current YubiKey.
    let hardwareKeyOptions: [HardwareKeyConfiguration]
    private var keepsHardwareKey: Bool { hardwareKeyChoice != nil }
    private let currentKeyFileFilename: String?
    private let currentKeyFileBookmarkData: Data?
    private let sessionKeyFileData: Data?
    private let loadCurrentKeyFile: CurrentKeyFileLoader
    private let changeOperation: ChangeOperation

    init(
        currentKeyFileFilename: String?,
        currentKeyFileBookmarkData: Data?,
        sessionKeyFileData: Data? = nil,
        hardwareKey: HardwareKeyConfiguration? = nil,
        hardwareKeyTransports: [HardwareKeyConfiguration.Transport] = [],
        loadCurrentKeyFile: @escaping CurrentKeyFileLoader,
        changeOperation: @escaping ChangeOperation
    ) {
        self.hardwareKey = hardwareKey
        self.hardwareKeyChoice = hardwareKey
        self.hardwareKeyOptions = HardwareKeyConfiguration.pickerOptions(transports: hardwareKeyTransports, current: hardwareKey)
        self.currentKeyFileFilename = currentKeyFileFilename
        self.currentKeyFileBookmarkData = currentKeyFileBookmarkData
        self.sessionKeyFileData = sessionKeyFileData
        self.loadCurrentKeyFile = loadCurrentKeyFile
        self.changeOperation = changeOperation
    }

    var passwordStrengthWarning: String? {
        guard let estimate = PasswordStrengthEstimator.estimate(newPassword) else { return nil }
        switch estimate.level {
        case .veryWeak, .weak:
            return String(localized: "This password is weak. You can still change the master key, but a longer unique password is safer.")
        case .good, .veryGood:
            return nil
        }
    }

    var keyFileSummary: String {
        switch keyFileChange {
        case .keepCurrent:
            if let currentKeyFileFilename {
                currentKeyFileFilename
            } else if sessionKeyFileData != nil {
                String(localized: "Key file used at unlock")
            } else {
                String(localized: "None")
            }
        case .replace:
            pickedKeyFileFilename ?? String(localized: "None")
        case .remove:
            String(localized: "None")
        }
    }

    var hasEffectiveKeyFile: Bool {
        switch keyFileChange {
        case .keepCurrent:
            hasCurrentKeyFile
        case .replace:
            pickedKeyFileData != nil
        case .remove:
            false
        }
    }

    /// With a YubiKey chosen, no other part of the key unlocks the database alone.
    var keyFileCaptionWithHardwareKey: String? {
        guard hardwareKeyChoice != nil else { return nil }
        return hasEffectiveKeyFile
            ? String(localized: "The database needs this key file after the change.")
            : String(localized: "The database needs no key file after the change.")
    }

    /// Whether the form asks for any change; `validate()` still decides whether it is valid.
    var canSave: Bool {
        !newPassword.isEmpty || !confirmPassword.isEmpty || keyFileChange != .keepCurrent || removesPassword
            || hardwareKeyChoice != hardwareKey
    }

    private var hasCurrentKeyFile: Bool {
        currentKeyFileBookmarkData != nil || currentKeyFileFilename != nil || sessionKeyFileData != nil
    }

    func selectKeyFile(url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        pickedKeyFileData = try Data(contentsOf: url)
        pickedKeyFileBookmarkData = try SecurityScopedBookmarkManager.makeBookmarkData(for: url, readOnly: true)
        pickedKeyFileFilename = url.lastPathComponent
        keyFileChange = .replace
        clearDisplayedErrors()
    }

    typealias KeyFileWrite = @Sendable (Data, URL) throws -> Void

    /// Writes a new key file only to `url`, with no temporary copy, wipes the
    /// generated bytes, then reads it back and selects it like a picked file.
    func createKeyFile(
        at url: URL,
        write: @escaping KeyFileWrite = { data, url in try data.write(to: url) },
        wipe: @escaping @Sendable (inout Data) -> Void = { SecureWipe.wipe(&$0) }
    ) async throws {
        let currentKeyFileData = [sessionKeyFileData].compactMap(\.self)
        try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            try KeyFileOverwriteGuard.check(url, keyFileData: currentKeyFileData)
            var bytes = try KDBXKeyFile.generate()
            defer { wipe(&bytes) }
            try write(bytes, url)
        }.value
        guard isCancelled == false else { return }
        try selectKeyFile(url: url)
    }

    func clearKeyFile() {
        pickedKeyFileData = nil
        pickedKeyFileBookmarkData = nil
        pickedKeyFileFilename = nil
        keyFileChange = hasCurrentKeyFile ? .remove : .keepCurrent
        removesPassword = false
        clearDisplayedErrors()
    }

    func clearSecrets() {
        newPassword = ""
        confirmPassword = ""
        pickedKeyFileData = nil
    }

    func cancelPendingChange() {
        isCancelled = true
        clearSecrets()
    }

    func validate() -> Bool {
        clearDisplayedErrors()

        guard newPassword == confirmPassword else {
            validationError = String(localized: "Password confirmation does not match.")
            return false
        }

        guard newPassword.isEmpty == false || hasEffectiveKeyFile || keepsHardwareKey else {
            validationError = DatabaseCreationService.CreationError.missingKeyComponent.localizedDescription
            return false
        }

        #if os(macOS)
        guard newPassword.isEmpty == false || removesPassword else {
            validationError = String(localized: "Enter a new master password, or select Remove Master Password.")
            return false
        }
        #endif

        return true
    }

    /// The confirmed Save: device-owner authentication, then the change. A
    /// cancelled prompt aborts quietly; any other failure is an error, and
    /// nothing is written unless authentication succeeded.
    func performConfirmedChange(authenticate: @MainActor () async throws -> Void) async -> Bool {
        guard isWorking == false, isAuthenticating == false, isCancelled == false, validate() else { return false }
        isAuthenticating = true
        do {
            try await authenticate()
        } catch {
            isAuthenticating = false
            if isCancelled == false, (error as? LAError)?.code != .userCancel {
                changeError = String(localized: "Authentication didn't complete. The master key was not changed.")
            }
            return false
        }
        isAuthenticating = false
        return await performChange()
    }

    /// The authentication request stays open through the rekey.
    func performConfirmedChange(session: DatabaseViewModel) async -> Bool {
        guard BiometricService.canAuthenticateDeviceOwner else {
            return await performConfirmedChange(authenticate: {})
        }
        let request = BiometricService.beginAuthenticationRequest()
        defer { BiometricService.endAuthenticationRequest(request) }
        return await performConfirmedChange { [weak session] in
            guard let session else { throw DatabaseViewModel.RekeyError.sessionUnavailable }
            try await session.secretAccess.authenticate(reason: String(localized: "Change master key"))
        }
    }

    func performChange() async -> Bool {
        guard hasCompleted == false, isWorking == false, isCancelled == false else { return false }
        guard validate() else { return false }

        isWorking = true
        defer {
            isWorking = false
        }

        // Captured before the awaits below: dismissal runs `clearSecrets()`
        // mid-flight, and re-reading the form afterwards would rekey with an
        // empty password.
        let password = newPassword
        let hardwareKeyChange: DatabaseViewModel.HardwareKeyChange = hardwareKeyChoice == hardwareKey
            ? .keep : .set(hardwareKeyChoice)

        let effectiveKeyFile: (data: Data?, bookmark: Data?, filename: String?)
        switch keyFileChange {
        case .keepCurrent:
            if currentKeyFileBookmarkData != nil || currentKeyFileFilename != nil {
                guard let current = await loadCurrentKeyFile() else {
                    changeError = String(localized: "The current key file could not be read. Select it again or clear it, then try again.")
                    return false
                }
                effectiveKeyFile = (current.data, currentKeyFileBookmarkData, currentKeyFileFilename ?? current.filename)
            } else if let sessionKeyFileData {
                // Picked manually at unlock with no persisted association:
                // keep requiring it without creating an association.
                effectiveKeyFile = (sessionKeyFileData, nil, nil)
            } else {
                effectiveKeyFile = (nil, nil, nil)
            }
        case .replace:
            effectiveKeyFile = (pickedKeyFileData, pickedKeyFileBookmarkData, pickedKeyFileFilename)
        case .remove:
            effectiveKeyFile = (nil, nil, nil)
        }

        guard isCancelled == false else { return false }

        do {
            try await changeOperation(
                password.isEmpty ? nil : password,
                effectiveKeyFile.data,
                effectiveKeyFile.bookmark,
                effectiveKeyFile.filename,
                hardwareKeyChange
            )
            clearSecrets()
            hasCompleted = true
            return true
        } catch let warning as CloudSaveRecoveryWarning {
            hasCompleted = true
            completedWarning = warning.localizedDescription
            return false
        } catch let warning as SaveDurabilityWarning {
            hasCompleted = true
            completedWarning = warning.localizedDescription
            return false
        } catch let warning as SaveAssociationWarning {
            hasCompleted = true
            completedWarning = warning.localizedDescription
            return false
        } catch let warning as SaveUnknownOutcomeWarning {
            hasCompleted = true
            completedWarning = warning.localizedDescription
            return false
        } catch let warning as DatabaseViewModel.HardwareKeyPreferenceWarning {
            hasCompleted = true
            completedWarning = warning.localizedDescription
            return false
        } catch let warning as SaveBookkeepingWarning {
            hasCompleted = true
            completedWarning = warning.localizedDescription
            return false
        } catch let failure as LocalSaveBeforeReplacementFailure where failure.underlying is SavePreReplacementRecoveryWarning {
            hasCompleted = true
            completedWarning = failure.localizedDescription
            return false
        } catch {
            changeError = Self.message(for: error)
            return false
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case DatabaseViewModel.RekeyError.sessionUnavailable:
            String(localized: "The database is locked. Unlock it and try again.")
        case DatabaseViewModel.RekeyError.databaseIsReadOnly:
            SaveError.databaseIsReadOnly.localizedDescription
        case DatabaseViewModel.RekeyError.saveInProgress:
            String(localized: "Another save is in progress. Wait for it to finish, then try again.")
        case DatabaseViewModel.RekeyError.unsavedChanges:
            String(localized: "Save or discard your changes before changing the master key.")
        case DatabaseViewModel.RekeyError.missingKeyComponent:
            DatabaseCreationService.CreationError.missingKeyComponent.localizedDescription
        case DatabaseViewModel.RekeyError.pendingUploadsExist:
            String(localized: "This database has changes waiting to upload. Let them finish uploading, then try again.")
        case DatabaseViewModel.RekeyError.conflict:
            String(localized: "The database file changed since it was opened. Reload the database and try again.")
        default:
            DatabaseOpenFailure.message(for: error)
        }
    }

    private func clearDisplayedErrors() {
        validationError = nil
        changeError = nil
    }
}
