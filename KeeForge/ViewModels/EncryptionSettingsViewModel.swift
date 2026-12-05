import CryptoKit
import Foundation
import KDBXKit

/// A key derivation the Encryption Settings screen writes. Wider than
/// creation's Argon2id presets: an existing database may also move to AES-KDF,
/// which new databases never get.
enum EncryptionSettingsKeyDerivation: Hashable, Sendable {
    case argon2id(DatabaseCreationKDFPreset)
    case aesKDF(rounds: UInt64)

    func kdfParameters() throws -> KDBXVariantMap {
        switch self {
        case .argon2id(let preset):
            try DatabaseCreationDefaults.argon2idKDFParameters(preset: preset)
        case .aesKDF(let rounds):
            try DatabaseCreationDefaults.aesKDFParameters(rounds: rounds)
        }
    }
}

/// Form state for the Encryption Settings screen (`../Views/DatabaseList/EncryptionSettingsView.swift`).
/// The re-encryption itself lives in `DatabaseViewModel.changeEncryptionSettings`;
/// the view injects it as a closure so this model stays testable without an
/// unlocked session.
///
/// Offers the same choices as database creation plus AES-KDF with editable
/// rounds. A file whose cipher or key derivation is outside that set keeps it
/// as a `nil` selection, which is never written unless the user picks one of
/// the offered values.
@MainActor @Observable
final class EncryptionSettingsViewModel {
    typealias ChangeOperation = @MainActor (
        _ cipher: DatabaseCreationCipher?,
        _ keyDerivation: EncryptionSettingsKeyDerivation?,
        _ isCompressed: Bool?
    ) async throws -> Void

    enum KeyDerivationOption: Hashable, Identifiable {
        case argon2id(DatabaseCreationKDFPreset)
        case aesKDF

        static let allCases: [KeyDerivationOption] =
            DatabaseCreationKDFPreset.allCases.map { .argon2id($0) } + [.aesKDF]

        var id: Self { self }

        var displayName: String {
            switch self {
            case .argon2id(let preset): preset.displayName
            case .aesKDF: "AES-KDF"
            }
        }
    }

    var cipher: DatabaseCreationCipher? {
        didSet { if cipher != oldValue { changeError = nil } }
    }
    var keyDerivation: KeyDerivationOption? {
        didSet { if keyDerivation != oldValue { changeError = nil; cancelBenchmark() } }
    }
    /// Only read while `keyDerivation` is `.aesKDF`.
    var aesKDFRoundsText: String {
        didSet { if aesKDFRoundsText != oldValue { changeError = nil; cancelBenchmark() } }
    }
    var isCompressed: Bool {
        didSet { if isCompressed != oldValue { changeError = nil } }
    }
    var changeError: String?
    private(set) var isWorking = false
    private(set) var completedWarning: String?
    private(set) var hasCompleted = false

    /// Seconds one key derivation with the given parameters takes.
    typealias Benchmark = @Sendable (KDBXVariantMap) throws -> Double
    private(set) var isBenchmarking = false
    private(set) var benchmarkSeconds: Double?
    private(set) var benchmarkError: String?
    private var benchmarkTask: Task<Void, Never>?
    /// The one benchmark derivation running in the app. A derivation cannot stop midway, so a
    /// cancelled one runs out before the next starts, in any sheet, and before Save re-encrypts.
    private static var runningBenchmark: Task<Double, Error>?
    private static var runningBenchmarkID: UUID?
    private let measure: Benchmark
    private let isSessionSaving: @MainActor () -> Bool

    let current: KDBXFileSummary
    private let initialCipher: DatabaseCreationCipher?
    private let initialKeyDerivation: EncryptionSettingsKeyDerivation?
    private let changeOperation: ChangeOperation

    init(current: KDBXFileSummary, measure: @escaping Benchmark = EncryptionSettingsViewModel.measureDerivation,
         isSessionSaving: @escaping @MainActor () -> Bool = { false },
         changeOperation: @escaping ChangeOperation) {
        self.current = current
        self.measure = measure
        self.isSessionSaving = isSessionSaving
        self.changeOperation = changeOperation
        initialCipher = Self.cipher(matching: current.cipher)
        initialKeyDerivation = Self.keyDerivation(matching: current.keyDerivation)
        cipher = initialCipher
        switch initialKeyDerivation {
        case .argon2id(let preset):
            keyDerivation = .argon2id(preset)
            aesKDFRoundsText = String(DatabaseCreationDefaults.aesKDFRounds)
        case .aesKDF(let rounds):
            keyDerivation = .aesKDF
            aesKDFRoundsText = String(rounds)
        case nil:
            keyDerivation = nil
            aesKDFRoundsText = String(DatabaseCreationDefaults.aesKDFRounds)
        }
        isCompressed = current.isCompressed
    }

    /// True when the file's cipher is not one creation offers, so the picker
    /// needs a "current" option to show it.
    var showsCurrentCipherOption: Bool {
        initialCipher == nil
    }

    var showsCurrentKDFOption: Bool {
        initialKeyDerivation == nil
    }

    var showsAESKDFRounds: Bool {
        keyDerivation == .aesKDF
    }

    /// Rounds the parser accepts, so a changed file always reopens.
    var aesKDFRounds: UInt64? {
        guard let rounds = UInt64(aesKDFRoundsText.trimmingCharacters(in: .whitespaces)),
              (1...KDBXKeyDerivation.aesKDFMaxRounds).contains(rounds) else {
            return nil
        }
        return rounds
    }

    var aesKDFRoundsError: String? {
        guard showsAESKDFRounds, aesKDFRounds == nil else { return nil }
        return String(localized: "Enter a number of rounds from 1 to \(KDBXKeyDerivation.aesKDFMaxRounds.formatted()).")
    }

    var currentCipherOptionTitle: String {
        String(localized: "\(current.cipherDisplayName) (Current)")
    }

    var currentKDFOptionTitle: String {
        String(localized: "\(current.keyDerivationDisplayName) (Current)")
    }

    var keyDerivationSummary: String {
        switch keyDerivation {
        case .argon2id(let preset):
            return String(localized: "Argon2id key derivation (\(preset.parameterSummary)).")
        case .aesKDF:
            let name = KeyDerivationOption.aesKDF.displayName
            guard let aesKDFRounds else { return name }
            let detail = String(localized: "\(aesKDFRounds.formatted()) rounds")
            return String(localized: "\(name) key derivation (\(detail)).")
        case nil:
            break
        }
        guard let detail = current.keyDerivationDetailText else {
            return current.keyDerivationDisplayName
        }
        return String(localized: "\(current.keyDerivationDisplayName) key derivation (\(detail)).")
    }

    /// The selection as it would be written; `nil` while AES-KDF rounds are
    /// invalid, which `canSave` refuses.
    private var selectedKeyDerivation: EncryptionSettingsKeyDerivation? {
        switch keyDerivation {
        case .argon2id(let preset): .argon2id(preset)
        case .aesKDF: aesKDFRounds.map { .aesKDF(rounds: $0) }
        case nil: nil
        }
    }

    var hasChanges: Bool {
        cipher != initialCipher
            || selectedKeyDerivation != initialKeyDerivation
            || aesKDFRoundsError != nil
            || isCompressed != current.isCompressed
    }

    var canSave: Bool {
        hasCompleted == false && hasChanges && aesKDFRoundsError == nil
    }

    var canBenchmark: Bool {
        selectedKeyDerivation != nil && !isWorking && !isBenchmarking && !isSessionSaving()
    }

    /// Times one derivation of the selected settings off the main actor, on a throwaway key.
    @discardableResult
    func benchmark() -> Task<Void, Never>? {
        guard canBenchmark, let selection = selectedKeyDerivation else { return nil }
        let measure = measure
        isBenchmarking = true
        benchmarkSeconds = nil
        benchmarkError = nil
        let task = Task { [weak self] in
            await Self.waitForRunningBenchmark()
            guard !Task.isCancelled, let saving = self?.isSessionSaving() else { return }
            guard !saving else {
                self?.isBenchmarking = false
                self?.benchmarkTask = nil
                return
            }
            let result = await Self.startBenchmark { try measure(try selection.kdfParameters()) }.result
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let seconds): benchmarkSeconds = seconds
            case .failure(let error): benchmarkError = error.localizedDescription
            }
            isBenchmarking = false
            benchmarkTask = nil
        }
        benchmarkTask = task
        return task
    }

    private static func waitForRunningBenchmark() async {
        while let running = runningBenchmark { _ = await running.result }
    }

    private static func startBenchmark(_ work: @escaping @Sendable () throws -> Double) -> Task<Double, Error> {
        let id = UUID()
        runningBenchmarkID = id
        let worker = Task { @MainActor in
            defer {
                if runningBenchmarkID == id { runningBenchmark = nil; runningBenchmarkID = nil }
            }
            return try await Task.detached(priority: .userInitiated) { try work() }.value
        }
        runningBenchmark = worker
        return worker
    }

    func cancelBenchmark() {
        benchmarkTask?.cancel()
        benchmarkTask = nil
        isBenchmarking = false
        benchmarkSeconds = nil
        benchmarkError = nil
    }

    nonisolated static func measureDerivation(_ parameters: KDBXVariantMap) throws -> Double {
        let start = ContinuousClock.now
        var derived = try KDBXKeyDerivation.deriveKey(compositeKey: SymmetricKey(size: .bits256),
                                                      parameters: parameters, policy: .mainApp)
        let elapsed = start.duration(to: .now)
        SecureWipe.wipe(&derived)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    func performChange() async -> Bool {
        guard hasCompleted == false, isWorking == false, canSave else { return false }

        cancelBenchmark()
        isWorking = true
        defer {
            isWorking = false
        }
        changeError = nil
        await Self.waitForRunningBenchmark()

        do {
            try await changeOperation(
                cipher != initialCipher ? cipher : nil,
                selectedKeyDerivation != initialKeyDerivation ? selectedKeyDerivation : nil,
                isCompressed != current.isCompressed ? isCompressed : nil
            )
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
        case DatabaseViewModel.EncryptionSettingsError.sessionUnavailable:
            String(localized: "The database is locked. Unlock it and try again.")
        case DatabaseViewModel.EncryptionSettingsError.databaseIsReadOnly:
            SaveError.databaseIsReadOnly.localizedDescription
        case DatabaseViewModel.EncryptionSettingsError.saveInProgress:
            String(localized: "Another save is in progress. Wait for it to finish, then try again.")
        case DatabaseViewModel.EncryptionSettingsError.unsavedChanges:
            String(localized: "Save or discard your changes before changing encryption settings.")
        case DatabaseViewModel.EncryptionSettingsError.pendingUploadsExist:
            String(localized: "This database has changes waiting to upload. Let them finish uploading, then try again.")
        case DatabaseViewModel.EncryptionSettingsError.conflict:
            String(localized: "The database file changed since it was opened. Reload the database and try again.")
        default:
            error.localizedDescription
        }
    }

    private static func cipher(matching cipher: KDBXOuterCipher?) -> DatabaseCreationCipher? {
        DatabaseCreationCipher.allCases.first { $0.outerCipher == cipher }
    }

    /// An Argon2id preset matches on the two values it sets; parallelism is
    /// device-derived at creation, so a preset written on another device still
    /// counts.
    private static func keyDerivation(
        matching keyDerivation: KDBXFileSummary.KeyDerivation
    ) -> EncryptionSettingsKeyDerivation? {
        switch keyDerivation {
        case .aesKDF(let rounds):
            return .aesKDF(rounds: rounds)
        case .argon2id(let iterations, let memoryBytes, _):
            return DatabaseCreationKDFPreset.allCases
                .first { $0.iterations == iterations && $0.memoryBytes == memoryBytes }
                .map { .argon2id($0) }
        case .argon2d, .unknown:
            return nil
        }
    }
}
