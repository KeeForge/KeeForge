import Observation
import XCTest
import KDBXKit
@testable import KeeForge

@MainActor
final class EncryptionSettingsViewModelTests: XCTestCase {
    private final class ChangeRecorder {
        var calls: [(cipher: DatabaseCreationCipher?, keyDerivation: EncryptionSettingsKeyDerivation?, isCompressed: Bool?)] = []
    }

    func testBookkeepingWarningEndsInvocationWithoutOfferingTheSameSettingsAgain() async {
        for warning in [SaveBookkeepingWarning() as any Error, CloudSaveRecoveryWarning()] {
            var calls = 0
            let vm = EncryptionSettingsViewModel(current: summary(isCompressed: true), changeOperation: { _, _, _ in
                calls += 1
                throw warning
            })
            vm.isCompressed = false
            let first = await vm.performChange()
            XCTAssertFalse(first)
            XCTAssertTrue(vm.hasCompleted)
            XCTAssertNotNil(vm.completedWarning)
            XCTAssertFalse(vm.canSave)
            vm.cipher = .chacha20
            XCTAssertTrue(vm.hasChanges)
            XCTAssertFalse(vm.canSave)
            let second = await vm.performChange()
            XCTAssertFalse(second)
            XCTAssertNotNil(vm.completedWarning)
            XCTAssertEqual(calls, 1)
        }
    }

    func testOfferedSettingsAreSelectedWithoutACurrentOption() {
        let viewModel = makeViewModel(
            current: summary(cipher: .chaCha20, keyDerivation: preset(.strong), isCompressed: true)
        )

        XCTAssertEqual(viewModel.cipher, .chacha20)
        XCTAssertEqual(viewModel.keyDerivation, .argon2id(.strong))
        XCTAssertTrue(viewModel.isCompressed)
        XCTAssertFalse(viewModel.showsCurrentCipherOption)
        XCTAssertFalse(viewModel.showsCurrentKDFOption)
        XCTAssertFalse(viewModel.hasChanges)
    }

    func testPresetMatchIgnoresParallelism() {
        let viewModel = makeViewModel(
            current: summary(
                keyDerivation: .argon2id(
                    iterations: DatabaseCreationKDFPreset.balanced.iterations,
                    memoryBytes: DatabaseCreationKDFPreset.balanced.memoryBytes,
                    parallelism: 7
                )
            )
        )

        XCTAssertEqual(viewModel.keyDerivation, .argon2id(.balanced))
    }

    func testSettingsOutsideTheOfferedSetKeepACurrentOption() {
        let viewModel = makeViewModel(
            current: summary(
                cipher: .twofish256CBC,
                keyDerivation: .argon2d(iterations: 2, memoryBytes: 64 << 20, parallelism: 2)
            )
        )

        XCTAssertNil(viewModel.cipher)
        XCTAssertNil(viewModel.keyDerivation)
        XCTAssertTrue(viewModel.showsCurrentCipherOption)
        XCTAssertTrue(viewModel.showsCurrentKDFOption)
        XCTAssertFalse(viewModel.showsAESKDFRounds)
        XCTAssertEqual(viewModel.currentCipherOptionTitle, "Twofish-256-CBC (Current)")
        XCTAssertEqual(viewModel.currentKDFOptionTitle, "Argon2d (Current)")
        XCTAssertFalse(viewModel.hasChanges)
    }

    func testArgon2idWithCustomCostsIsNotMistakenForAPreset() {
        let viewModel = makeViewModel(
            current: summary(keyDerivation: .argon2id(iterations: 2, memoryBytes: 64 << 20, parallelism: 2))
        )

        XCTAssertNil(viewModel.keyDerivation)
        XCTAssertTrue(viewModel.showsCurrentKDFOption)
    }

    func testPerformChangePassesOnlyTheChangedSettings() async {
        let recorder = ChangeRecorder()
        let viewModel = makeViewModel(
            current: summary(cipher: .aes256CBC, keyDerivation: .aesKDF(rounds: 60_000), isCompressed: true),
            recorder: recorder
        )

        viewModel.isCompressed = false
        XCTAssertTrue(viewModel.hasChanges)
        let succeeded = await viewModel.performChange()

        XCTAssertTrue(succeeded)
        XCTAssertEqual(recorder.calls.count, 1)
        XCTAssertNil(recorder.calls.first?.cipher)
        XCTAssertNil(recorder.calls.first?.keyDerivation, "An unchanged AES-KDF must not be rewritten")
        XCTAssertEqual(recorder.calls.first?.isCompressed, false)
    }

    func testPerformChangePassesChosenCipherAndPreset() async {
        let recorder = ChangeRecorder()
        let viewModel = makeViewModel(
            current: summary(cipher: .twofish256CBC, keyDerivation: .aesKDF(rounds: 60_000), isCompressed: true),
            recorder: recorder
        )

        viewModel.cipher = .chacha20
        viewModel.keyDerivation = .argon2id(.maximum)
        _ = await viewModel.performChange()

        XCTAssertEqual(recorder.calls.first?.cipher, .chacha20)
        XCTAssertEqual(recorder.calls.first?.keyDerivation, .argon2id(.maximum))
        XCTAssertNil(recorder.calls.first?.isCompressed)
    }

    func testReturningToTheCurrentValuesIsNotAChange() async {
        let recorder = ChangeRecorder()
        let viewModel = makeViewModel(
            current: summary(cipher: .twofish256CBC, keyDerivation: preset(.balanced)),
            recorder: recorder
        )

        viewModel.cipher = .aes256
        viewModel.cipher = nil
        viewModel.keyDerivation = .argon2id(.strong)
        viewModel.keyDerivation = .argon2id(.balanced)

        XCTAssertFalse(viewModel.hasChanges)
        let succeeded = await viewModel.performChange()
        XCTAssertFalse(succeeded)
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func testFailureShowsMessageAndEditingClearsIt() async {
        let viewModel = EncryptionSettingsViewModel(
            current: summary(isCompressed: true),
            changeOperation: { _, _, _ in
                throw DatabaseViewModel.EncryptionSettingsError.pendingUploadsExist
            }
        )

        viewModel.isCompressed = false
        let succeeded = await viewModel.performChange()

        XCTAssertFalse(succeeded)
        XCTAssertFalse(viewModel.isWorking)
        XCTAssertEqual(
            viewModel.changeError,
            "This database has changes waiting to upload. Let them finish uploading, then try again."
        )

        viewModel.cipher = .chacha20
        XCTAssertNil(viewModel.changeError)
    }

    func testMessagesCoverEveryRejection() {
        let errors: [DatabaseViewModel.EncryptionSettingsError] = [
            .sessionUnavailable,
            .databaseIsReadOnly,
            .saveInProgress,
            .unsavedChanges,
            .pendingUploadsExist,
            .conflict,
        ]
        let messages = errors.map { EncryptionSettingsViewModel.message(for: $0) }

        XCTAssertEqual(Set(messages).count, errors.count)
        for (error, message) in zip(errors, messages) {
            XCTAssertNotEqual(message, error.localizedDescription, "\(error) has no user-facing message")
        }
        XCTAssertEqual(
            EncryptionSettingsViewModel.message(for: SaveError.reencryptionVerificationFailed),
            SaveError.reencryptionVerificationFailed.localizedDescription
        )
    }

    func testKeyDerivationSummaryDescribesTheSelection() throws {
        let viewModel = makeViewModel(
            current: summary(keyDerivation: .aesKDF(rounds: 60_000))
        )

        let rounds = try XCTUnwrap(viewModel.current.keyDerivationDetailText)
        XCTAssertEqual(viewModel.keyDerivationSummary, "AES-KDF key derivation (\(rounds)).")

        viewModel.keyDerivation = .argon2id(.balanced)
        XCTAssertEqual(
            viewModel.keyDerivationSummary,
            "Argon2id key derivation (\(DatabaseCreationKDFPreset.balanced.parameterSummary))."
        )
    }

    // MARK: - AES-KDF

    func testAESKDFFileIsSelectedWithItsRounds() {
        let viewModel = makeViewModel(current: summary(keyDerivation: .aesKDF(rounds: 60_000)))

        XCTAssertEqual(viewModel.keyDerivation, .aesKDF)
        XCTAssertEqual(viewModel.aesKDFRoundsText, "60000")
        XCTAssertEqual(viewModel.aesKDFRounds, 60_000)
        XCTAssertTrue(viewModel.showsAESKDFRounds)
        XCTAssertFalse(viewModel.showsCurrentKDFOption, "AES-KDF is an offered choice, not a (Current) one")
        XCTAssertNil(viewModel.aesKDFRoundsError)
        XCTAssertFalse(viewModel.hasChanges)
    }

    func testAESKDFIsOfferedAfterTheArgon2idPresets() {
        XCTAssertEqual(
            EncryptionSettingsViewModel.KeyDerivationOption.allCases,
            [.argon2id(.balanced), .argon2id(.strong), .argon2id(.maximum), .aesKDF]
        )
        XCTAssertEqual(EncryptionSettingsViewModel.KeyDerivationOption.aesKDF.displayName, "AES-KDF")
    }

    func testChoosingAESKDFPassesTheDefaultRounds() async {
        let recorder = ChangeRecorder()
        let viewModel = makeViewModel(current: summary(keyDerivation: preset(.balanced)), recorder: recorder)
        XCTAssertFalse(viewModel.showsAESKDFRounds)

        viewModel.keyDerivation = .aesKDF

        XCTAssertTrue(viewModel.showsAESKDFRounds)
        XCTAssertEqual(viewModel.aesKDFRounds, DatabaseCreationDefaults.aesKDFRounds)
        XCTAssertTrue(viewModel.canSave)
        let succeeded = await viewModel.performChange()

        XCTAssertTrue(succeeded)
        XCTAssertEqual(recorder.calls.count, 1)
        XCTAssertNil(recorder.calls.first?.cipher, "Choosing AES-KDF must not touch the cipher")
        XCTAssertEqual(recorder.calls.first?.keyDerivation, .aesKDF(rounds: DatabaseCreationDefaults.aesKDFRounds))
        XCTAssertNil(recorder.calls.first?.isCompressed)
    }

    func testChangingAESKDFRoundsPassesTheNewRounds() async {
        let recorder = ChangeRecorder()
        let viewModel = makeViewModel(current: summary(keyDerivation: .aesKDF(rounds: 60_000)), recorder: recorder)

        viewModel.aesKDFRoundsText = "060000"
        XCTAssertFalse(viewModel.hasChanges, "The same rounds are not a change")

        viewModel.aesKDFRoundsText = "2000000"
        XCTAssertTrue(viewModel.canSave)
        _ = await viewModel.performChange()

        XCTAssertEqual(recorder.calls.first?.keyDerivation, .aesKDF(rounds: 2_000_000))
    }

    func testInvalidAESKDFRoundsBlockSaving() async {
        let recorder = ChangeRecorder()
        let viewModel = makeViewModel(current: summary(keyDerivation: .aesKDF(rounds: 60_000)), recorder: recorder)

        for text in ["", "0", "12a", "-5", "1 000", String(KDBXKeyDerivation.aesKDFMaxRounds + 1)] {
            viewModel.aesKDFRoundsText = text
            XCTAssertNil(viewModel.aesKDFRounds, text)
            XCTAssertNotNil(viewModel.aesKDFRoundsError, text)
            XCTAssertTrue(viewModel.hasChanges, text)
            XCTAssertFalse(viewModel.canSave, text)
            let succeeded = await viewModel.performChange()
            XCTAssertFalse(succeeded, text)
        }
        XCTAssertTrue(recorder.calls.isEmpty)
        XCTAssertEqual(viewModel.keyDerivationSummary, "AES-KDF")

        viewModel.aesKDFRoundsText = String(KDBXKeyDerivation.aesKDFMaxRounds)
        XCTAssertNil(viewModel.aesKDFRoundsError)
        XCTAssertTrue(viewModel.canSave)
    }

    func testLeavingAESKDFIgnoresItsRoundsField() async {
        let recorder = ChangeRecorder()
        let viewModel = makeViewModel(current: summary(keyDerivation: .aesKDF(rounds: 60_000)), recorder: recorder)

        viewModel.aesKDFRoundsText = ""
        viewModel.keyDerivation = .argon2id(.balanced)

        XCTAssertFalse(viewModel.showsAESKDFRounds)
        XCTAssertNil(viewModel.aesKDFRoundsError)
        XCTAssertTrue(viewModel.canSave)
        _ = await viewModel.performChange()

        XCTAssertEqual(recorder.calls.first?.keyDerivation, .argon2id(.balanced))
    }

    func testAESKDFSummaryFollowsTheEditedRounds() {
        let viewModel = makeViewModel(current: summary(keyDerivation: preset(.balanced)))

        viewModel.keyDerivation = .aesKDF
        viewModel.aesKDFRoundsText = "250000"

        let expected = KDBXFileSummary(
            formatVersion: .kdbx4(minor: 0),
            cipher: .aes256CBC,
            isCompressed: true,
            keyDerivation: .aesKDF(rounds: 250_000)
        )
        let rounds = expected.keyDerivationDetailText ?? ""
        XCTAssertEqual(viewModel.keyDerivationSummary, "AES-KDF key derivation (\(rounds)).")
    }

    func testAESKDFParametersMatchWhatKeePassWrites() throws {
        let parameters = try EncryptionSettingsKeyDerivation.aesKDF(rounds: 123_456).kdfParameters()

        XCTAssertEqual(parameters.bytes("$UUID"), KDBXKeyDerivation.Algorithm.aesKDF.uuid)
        XCTAssertEqual(parameters["R"], .uint64(123_456))
        XCTAssertEqual(parameters.bytes("S")?.count, 32, "AES-KDF takes a 256-bit seed")
        XCTAssertEqual(Set(parameters.entries.keys), ["$UUID", "R", "S"])
    }

    // MARK: - Benchmark

    private final class BenchmarkProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0
        private var _onMain: [Bool] = []
        private var _running = 0
        private var _maxRunning = 0
        private var _timedOut = false
        private let release = DispatchSemaphore(value: 0)
        var holds = false
        var results: [Double] = [0.64]
        var onStart: (@Sendable (Int) -> Void)?
        var calls: Int { lock.withLock { _calls } }
        var onMain: [Bool] { lock.withLock { _onMain } }
        var maxRunning: Int { lock.withLock { _maxRunning } }
        var timedOut: Bool { lock.withLock { _timedOut } }

        func releaseNext() {
            release.signal()
        }

        func measure(_ parameters: KDBXVariantMap) throws -> Double {
            let (callIndex, callback, result) = lock.withLock { () -> (Int, (@Sendable (Int) -> Void)?, Double) in
                _calls += 1
                _onMain.append(Thread.isMainThread)
                _running += 1
                _maxRunning = max(_maxRunning, _running)
                let result = results[min(_calls - 1, max(results.count - 1, 0))]
                return (_calls, onStart, result)
            }
            callback?(callIndex)
            if holds && release.wait(timeout: .now() + 5) == .timedOut {
                lock.withLock { _timedOut = true }
            }
            lock.withLock { _running -= 1 }
            XCTAssertNotNil(parameters.bytes("$UUID"))
            return result
        }
    }

    private func makeBenchmarkViewModel(_ probe: BenchmarkProbe) -> EncryptionSettingsViewModel {
        EncryptionSettingsViewModel(current: summary(), measure: { try probe.measure($0) }) { _, _, _ in }
    }

    func testBenchmarkRunsOffTheMainThreadOnlyWhenAsked() async throws {
        let probe = BenchmarkProbe()
        let viewModel = makeBenchmarkViewModel(probe)
        viewModel.keyDerivation = .argon2id(.strong)
        viewModel.keyDerivation = .aesKDF
        viewModel.aesKDFRoundsText = "2000"
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(probe.calls, 0, "Nothing runs without the button")
        XCTAssertFalse(viewModel.isBenchmarking)

        let task = try XCTUnwrap(viewModel.benchmark())
        XCTAssertTrue(viewModel.isBenchmarking)
        XCTAssertFalse(viewModel.canBenchmark)
        await task.value

        XCTAssertEqual(probe.calls, 1)
        XCTAssertEqual(probe.onMain, [false])
        XCTAssertEqual(viewModel.benchmarkSeconds, 0.64)
        XCTAssertFalse(viewModel.isBenchmarking)
        XCTAssertTrue(viewModel.hasChanges, "The benchmark does not undo the edit")
    }

    func testBenchmarkIsRefusedForInvalidRoundsOrTheCurrentOption() {
        let probe = BenchmarkProbe()
        let viewModel = makeBenchmarkViewModel(probe)
        viewModel.keyDerivation = .aesKDF
        viewModel.aesKDFRoundsText = "0"
        XCTAssertFalse(viewModel.canBenchmark)
        XCTAssertNil(viewModel.benchmark())

        let current = EncryptionSettingsViewModel(current: summary(keyDerivation: .argon2d(iterations: 2, memoryBytes: 64 << 20, parallelism: 2)),
                                                  measure: { try probe.measure($0) }) { _, _, _ in }
        XCTAssertFalse(current.canBenchmark, "\"(Current)\" is not a setting KeeForge writes")
        XCTAssertEqual(current.currentKDFOptionTitle, "Argon2d (Current)")
        XCTAssertEqual(probe.calls, 0)
    }

    func testCancelledBenchmarkDiscardsItsResultAndTheNextWaitsForIt() async throws {
        let probe = BenchmarkProbe()
        probe.holds = true
        probe.results = [0.32, 0.91]
        let firstStarted = expectation(description: "first derivation starts")
        let secondStarted = expectation(description: "second derivation starts")
        probe.onStart = { call in
            if call == 1 { firstStarted.fulfill() }
            if call == 2 { secondStarted.fulfill() }
        }
        defer {
            probe.releaseNext()
            probe.releaseNext()
        }
        let viewModel = makeBenchmarkViewModel(probe)
        let first = try XCTUnwrap(viewModel.benchmark())
        await fulfillment(of: [firstStarted], timeout: 2)

        viewModel.keyDerivation = .argon2id(.maximum)
        XCTAssertFalse(viewModel.isBenchmarking)
        let second = try XCTUnwrap(viewModel.benchmark())
        await Task.yield()
        XCTAssertEqual(probe.calls, 1, "A derivation cannot stop midway, so the next waits for it")

        probe.releaseNext()
        await first.value
        XCTAssertNil(viewModel.benchmarkSeconds, "The cancelled first derivation must not publish")
        await fulfillment(of: [secondStarted], timeout: 2)
        viewModel.cancelBenchmark()
        probe.releaseNext()
        await second.value

        XCTAssertFalse(probe.timedOut)
        XCTAssertNil(viewModel.benchmarkSeconds, "A cancelled measurement is never shown")
        XCTAssertFalse(viewModel.isBenchmarking)
        XCTAssertEqual(probe.maxRunning, 1)
    }

    func testSavingCancelsABenchmark() async throws {
        let probe = BenchmarkProbe()
        probe.holds = true
        probe.results = [0.32]
        let benchmarkStarted = expectation(description: "benchmark derivation starts")
        probe.onStart = { call in
            if call == 1 { benchmarkStarted.fulfill() }
        }
        defer { probe.releaseNext() }
        let recorder = ChangeRecorder()
        let viewModel = EncryptionSettingsViewModel(current: summary(), measure: { try probe.measure($0) }) { cipher, kdf, compressed in
            recorder.calls.append((cipher, kdf, compressed))
        }
        viewModel.cipher = .chacha20
        let benchmark = try XCTUnwrap(viewModel.benchmark())
        await fulfillment(of: [benchmarkStarted], timeout: 2)

        let working = expectation(description: "save enters working state")
        @MainActor
        final class WorkingObserver {
            let satisfied: XCTestExpectation
            let viewModel: EncryptionSettingsViewModel
            var fulfilled = false
            init(satisfied: XCTestExpectation, viewModel: EncryptionSettingsViewModel) {
                self.satisfied = satisfied
                self.viewModel = viewModel
            }
            func start() {
                withObservationTracking {
                    if viewModel.isWorking, !fulfilled {
                        fulfilled = true
                        satisfied.fulfill()
                    }
                } onChange: { [weak self] in
                    Task { @MainActor in self?.start() }
                }
            }
        }
        let observer = WorkingObserver(satisfied: working, viewModel: viewModel)
        observer.start()
        let save = Task { await viewModel.performChange() }
        await fulfillment(of: [working], timeout: 2)
        withExtendedLifetime(observer) {}
        XCTAssertTrue(viewModel.isWorking)
        XCTAssertEqual(recorder.calls.count, 0, "Save re-encrypts only once the benchmark's derivation has run out")
        probe.releaseNext()
        await benchmark.value
        let saved = await save.value

        XCTAssertFalse(probe.timedOut)
        XCTAssertTrue(saved)
        XCTAssertEqual(recorder.calls.count, 1)
        XCTAssertNil(viewModel.benchmarkSeconds)
        XCTAssertFalse(viewModel.isBenchmarking)
    }

    func testBenchmarksInDifferentSheetsNeverDeriveAtOnce() async throws {
        let probe = BenchmarkProbe()
        probe.holds = true
        probe.results = [0.32, 0.91]
        let firstStarted = expectation(description: "first sheet derivation starts")
        let secondStarted = expectation(description: "second sheet derivation starts")
        probe.onStart = { call in
            if call == 1 { firstStarted.fulfill() }
            if call == 2 { secondStarted.fulfill() }
        }
        defer {
            probe.releaseNext()
            probe.releaseNext()
        }
        let first = makeBenchmarkViewModel(probe)
        let second = makeBenchmarkViewModel(probe)
        let firstRun = try XCTUnwrap(first.benchmark())
        await fulfillment(of: [firstStarted], timeout: 2)
        first.cancelBenchmark()
        let secondRun = try XCTUnwrap(second.benchmark())
        await Task.yield()
        XCTAssertEqual(probe.calls, 1, "The other sheet waits for the running derivation")
        probe.releaseNext()
        await firstRun.value
        await fulfillment(of: [secondStarted], timeout: 2)
        probe.releaseNext()
        await secondRun.value

        XCTAssertFalse(probe.timedOut)
        XCTAssertEqual(probe.maxRunning, 1)
        XCTAssertNil(first.benchmarkSeconds)
        XCTAssertEqual(second.benchmarkSeconds, 0.91)
    }

    func testNoBenchmarkWhileTheDatabaseIsSaving() async {
        let probe = BenchmarkProbe()
        var saving = true
        let viewModel = EncryptionSettingsViewModel(current: summary(), measure: { try probe.measure($0) },
                                                    isSessionSaving: { saving }) { _, _, _ in }
        XCTAssertFalse(viewModel.canBenchmark)
        XCTAssertNil(viewModel.benchmark())
        saving = false
        XCTAssertTrue(viewModel.canBenchmark)
        await viewModel.benchmark()?.value
        XCTAssertEqual(probe.calls, 1)
    }

    func testRealMeasurementDerivesTheSelectedParameters() throws {
        let parameters = try EncryptionSettingsKeyDerivation.aesKDF(rounds: 1_000).kdfParameters()
        XCTAssertGreaterThanOrEqual(try EncryptionSettingsViewModel.measureDerivation(parameters), 0)
    }

    // MARK: - Helpers

    private func makeViewModel(
        current: KDBXFileSummary,
        recorder: ChangeRecorder = ChangeRecorder()
    ) -> EncryptionSettingsViewModel {
        EncryptionSettingsViewModel(current: current) { cipher, keyDerivation, isCompressed in
            recorder.calls.append((cipher, keyDerivation, isCompressed))
        }
    }

    private func summary(
        cipher: KDBXOuterCipher = .aes256CBC,
        keyDerivation: KDBXFileSummary.KeyDerivation = .argon2id(
            iterations: DatabaseCreationKDFPreset.balanced.iterations,
            memoryBytes: DatabaseCreationKDFPreset.balanced.memoryBytes,
            parallelism: 2
        ),
        isCompressed: Bool = true
    ) -> KDBXFileSummary {
        KDBXFileSummary(
            formatVersion: .kdbx4(minor: 0),
            cipher: cipher,
            isCompressed: isCompressed,
            keyDerivation: keyDerivation
        )
    }

    private func preset(_ preset: DatabaseCreationKDFPreset) -> KDBXFileSummary.KeyDerivation {
        .argon2id(iterations: preset.iterations, memoryBytes: preset.memoryBytes, parallelism: 2)
    }
}
