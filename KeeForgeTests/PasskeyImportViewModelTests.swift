import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class PasskeyImportViewModelTests: XCTestCase {
    private final class ImportRecorder {
        var calls: [(drafts: [EntryDraftPayload], groupID: UUID)] = []
        var outcome: DatabaseViewModel.PasswordImportOutcome = .saved
        var error: Error?
    }

    /// Counts reads and lets a test hold one until it decides the outcome.
    private actor ExportReader {
        private(set) var reads = 0
        private var gate: CheckedContinuation<Void, Never>?
        private var holds: Bool

        init(holds: Bool = false) {
            self.holds = holds
        }

        func read(_ batch: ExchangedPasskeyBatch?) async throws -> ExchangedPasskeyBatch {
            reads += 1
            if holds {
                await withCheckedContinuation { gate = $0 }
            }
            guard let batch else { throw CocoaError(.fileReadCorruptFile) }
            return batch
        }

        func release() {
            holds = false
            gate?.resume()
            gate = nil
        }

        var isHolding: Bool { gate != nil }
    }

    private let groupID = UUID()

    func testLoadReadsTheExportOnceAndBuildsThePreview() async throws {
        let reader = ExportReader()
        let model = makeViewModel(reader: reader, batch: batch([passkey(), passkey()]))

        await model.load()
        await model.load()

        let reads = await reader.reads
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.preview?.items.count, 2)
        XCTAssertTrue(model.hasFinishedLoading)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.canImport)
    }

    func testLoadSkipsPasskeysTheDatabaseAlreadyHas() async throws {
        let stored = passkey()
        let model = makeViewModel(
            batch: batch([stored, passkey()]),
            existing: [PasskeyImport.Identity(relyingPartyID: stored.relyingPartyID, credentialID: stored.credentialID)]
        )

        await model.load()

        XCTAssertEqual(model.preview?.items.count, 1)
        XCTAssertEqual(model.preview?.skippedPasskeys.map(\.reason), [.alreadyInDatabase])
    }

    func testAFailedReadReportsAnErrorAndIsNotRetried() async throws {
        let reader = ExportReader()
        let model = makeViewModel(reader: reader, batch: nil)

        await model.load()
        await model.load()

        let reads = await reader.reads
        XCTAssertEqual(reads, 1)
        XCTAssertNil(model.preview)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.hasFinishedLoading)
        XCTAssertFalse(model.canImport)
    }

    func testASystemThatCannotReportExtensionStateAsksForAnUpdate() async {
        let model = PasskeyImportViewModel(
            destinationGroupID: groupID,
            existingPasskeys: { [] },
            importOperation: { _, _ in
                XCTFail("Nothing may be imported")
                return .saved
            },
            loader: { throw PasskeyImportViewModel.LoadFailure.systemUpdateRequired }
        )

        await model.load()

        XCTAssertNil(model.preview)
        XCTAssertEqual(model.errorMessage, String(localized: "Importing passkeys needs a newer system version. Update this device, then export the passkeys again."))
        XCTAssertTrue(model.hasFinishedLoading)
        XCTAssertFalse(model.canImport)
    }

    func testDiscardingWhileReadingDropsTheLateResult() async throws {
        let reader = ExportReader(holds: true)
        let model = makeViewModel(reader: reader, batch: batch([passkey()]))

        let load = Task { await model.load() }
        while await reader.isHolding == false {
            await Task.yield()
        }
        XCTAssertTrue(model.isLoading)
        model.discardPreview()
        XCTAssertFalse(model.isLoading)
        await reader.release()
        await load.value

        XCTAssertNil(model.preview)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.canImport)
        await model.load()
        let reads = await reader.reads
        XCTAssertEqual(reads, 1, "the export is never read a second time")
    }

    func testImportHandsTheDraftsToTheSavePathAndDropsThePreview() async throws {
        let recorder = ImportRecorder()
        let model = makeViewModel(batch: batch([passkey(), passkey()]), recorder: recorder)
        await model.load()
        let destination = UUID()
        model.destinationGroupID = destination

        await model.performImport()

        XCTAssertEqual(recorder.calls.count, 1)
        XCTAssertEqual(recorder.calls.first?.groupID, destination)
        XCTAssertEqual(recorder.calls.first?.drafts.count, 2)
        XCTAssertEqual(model.summary, .init(importedCount: 2, skippedCount: 0, outcome: .saved))
        XCTAssertNil(model.preview, "the private keys are dropped once they are in the database")
        XCTAssertFalse(model.canImport)
        await model.performImport()
        XCTAssertEqual(recorder.calls.count, 1)
    }

    func testImportCountsSkippedPasskeysAndKeepsTheSaveOutcome() async throws {
        let recorder = ImportRecorder()
        recorder.outcome = .awaitingConflictResolution
        var unsupported = passkey()
        unsupported.privateKey = P384.Signing.PrivateKey().derRepresentation
        let model = makeViewModel(batch: batch([passkey(), unsupported]), recorder: recorder)
        await model.load()

        await model.performImport()

        XCTAssertEqual(model.summary, .init(importedCount: 1, skippedCount: 1, outcome: .awaitingConflictResolution))
    }

    func testAFailedImportKeepsThePreviewAndExplainsWhy() async throws {
        let recorder = ImportRecorder()
        recorder.error = DatabaseViewModel.PasswordImportFailure.destinationUnavailable
        let model = makeViewModel(batch: batch([passkey()]), recorder: recorder)
        await model.load()

        await model.performImport()

        XCTAssertNil(model.summary)
        XCTAssertNotNil(model.preview)
        XCTAssertEqual(model.errorMessage, String(localized: "The selected group no longer exists. Choose another group."))
        recorder.error = DatabaseViewModel.PasswordImportFailure.sessionUnavailable
        await model.performImport()
        XCTAssertEqual(model.errorMessage, String(localized: "Unlock the database to import passkeys."))
    }

    func testNothingToImportDisablesImport() async throws {
        var unsupported = passkey()
        unsupported.privateKey = Data([1, 2, 3])
        let recorder = ImportRecorder()
        let model = makeViewModel(batch: batch([unsupported]), recorder: recorder)
        await model.load()

        XCTAssertFalse(model.canImport)
        await model.performImport()
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    // MARK: - Helpers

    private func makeViewModel(
        reader: ExportReader = ExportReader(),
        batch: ExchangedPasskeyBatch?,
        existing: Set<PasskeyImport.Identity> = [],
        recorder: ImportRecorder = ImportRecorder()
    ) -> PasskeyImportViewModel {
        PasskeyImportViewModel(
            destinationGroupID: groupID,
            existingPasskeys: { existing },
            importOperation: { drafts, groupID in
                recorder.calls.append((drafts, groupID))
                if let error = recorder.error {
                    throw error
                }
                return recorder.outcome
            },
            loader: { try await reader.read(batch) }
        )
    }

    private func passkey() -> ExchangedPasskey {
        ExchangedPasskey(
            itemTitle: "Example", relyingPartyID: "example.com", userName: "alice", userDisplayName: "Alice",
            credentialID: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
            userHandle: Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            privateKey: P256.Signing.PrivateKey().derRepresentation
        )
    }

    private func batch(_ passkeys: [ExchangedPasskey]) -> ExchangedPasskeyBatch {
        ExchangedPasskeyBatch(sourceName: "Other App", passkeys: passkeys, otherCredentialCount: 0)
    }
}
