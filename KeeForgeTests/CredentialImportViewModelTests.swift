import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class CredentialImportViewModelTests: XCTestCase {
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

        func read(_ batch: ExchangedCredentialBatch?) async throws -> ExchangedCredentialBatch {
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
        XCTAssertEqual(model.preview?.passkeys.items.count, 2)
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

        XCTAssertEqual(model.preview?.passkeys.items.count, 1)
        XCTAssertEqual(model.preview?.passkeys.skippedPasskeys.map(\.reason), [.alreadyInDatabase])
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
        let model = CredentialImportViewModel(
            destinationGroupID: groupID,
            existingPasskeys: { [] },
            duplicateCandidates: { ItemImportDuplicateCandidates() },
            importOperation: { _, _ in
                XCTFail("Nothing may be imported")
                return .saved
            },
            loader: { throw CredentialImportViewModel.LoadFailure.systemUpdateRequired }
        )

        await model.load()

        XCTAssertNil(model.preview)
        XCTAssertEqual(model.errorMessage, String(localized: "Importing from another app needs a newer system version. Update this device, then export the items again."))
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
        XCTAssertEqual(model.errorMessage, String(localized: "Unlock the database to import the items."))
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

    func testImportAddsItemsAndPasskeysTogether() async throws {
        let recorder = ImportRecorder()
        let model = makeViewModel(
            batch: batch([passkey()], items: [login("Mail", url: "https://mail.example", userName: "ada")]),
            recorder: recorder
        )
        await model.load()

        XCTAssertEqual(model.itemsToImport.map(\.title), ["Mail"])
        XCTAssertTrue(model.canImport)
        await model.performImport()

        XCTAssertEqual(recorder.calls.first?.drafts.map(\.title), ["Mail", "Example"])
        XCTAssertEqual(model.summary, .init(importedCount: 2, skippedCount: 0, outcome: .saved))
        XCTAssertNil(model.preview, "the passwords are dropped once they are in the database")
    }

    func testLikelyDuplicatesAreSkippedUnlessTheUserKeepsThem() async throws {
        let recorder = ImportRecorder()
        let items = [
            login("Stored", url: "https://Stored.example", userName: "ada"),
            login("New", url: "https://new.example", userName: "ada"),
            login("New again", url: "https://new.example", userName: "ada"),
        ]
        let model = makeViewModel(
            batch: batch([], items: items),
            existingLogins: [.init(title: "Other title", username: "ada", url: "https://stored.example")],
            recorder: recorder
        )
        await model.load()

        XCTAssertEqual(model.preview?.likelyDuplicateItems, [0, 2])
        XCTAssertEqual(model.itemsToImport.map(\.title), ["New"])
        model.skipsLikelyDuplicates = false
        XCTAssertEqual(model.itemsToImport.map(\.title), ["Stored", "New", "New again"])
        model.skipsLikelyDuplicates = true

        await model.performImport()

        XCTAssertEqual(recorder.calls.first?.drafts.map(\.title), ["New"])
        XCTAssertEqual(model.summary, .init(importedCount: 1, skippedCount: 2, outcome: .saved))
    }

    func testOnlyDuplicatesLeaveNothingToImportUntilTheyAreKept() async throws {
        let model = makeViewModel(
            batch: batch([], items: [login("Stored", url: "https://stored.example", userName: "ada")]),
            existingLogins: [.init(title: "Stored", username: "ada", url: "https://stored.example")]
        )
        await model.load()

        XCTAssertFalse(model.hasAnythingToImport)
        XCTAssertFalse(model.canImport)
        model.skipsLikelyDuplicates = false
        XCTAssertTrue(model.hasAnythingToImport)
        XCTAssertTrue(model.canImport)
    }

    func testSkippedItemsAreCountedAndNeverImported() async throws {
        let recorder = ImportRecorder()
        let twoLogins = ExchangedItem(title: "Two", logins: [.init(userName: "a", password: "1"), .init(userName: "b", password: "2")])
        let model = makeViewModel(
            batch: batch([], items: [twoLogins, login("Mail", url: "https://mail.example", userName: "ada")]),
            recorder: recorder
        )
        await model.load()

        XCTAssertEqual(model.preview?.items.skippedItems.map(\.reason), [.severalOfAKind])
        await model.performImport()

        XCTAssertEqual(recorder.calls.first?.drafts.map(\.title), ["Mail"])
        XCTAssertEqual(model.summary, .init(importedCount: 1, skippedCount: 1, outcome: .saved))
    }

    func testImportThroughTheSessionAddsNewEntriesAndLeavesExistingOnesAlone() async throws {
        let key = SymmetricKey(size: .bits256)
        var stored = KPEntry(title: "Stored", username: "ada", password: try EncryptedValue.encrypt("old", using: key),
                             url: "https://stored.example")
        stored.lastModificationTime = Date(timeIntervalSince1970: 1_700_000_000)
        let database = KPGroup(name: "Database", entries: [stored])
        let root = KPGroup(name: "Root", groups: [database])
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, key: key, bundle: Bundle(for: Self.self))
        defer { session.lockRequest(force: true) }
        let exported = batch([passkey()], items: [
            login("Stored", url: "https://stored.example", userName: "ada"),
            ExchangedItem(title: "Card", cards: [.init(number: "4111111111111111", verificationNumber: "123")]),
        ])
        let model = CredentialImportView.makeModel(session: session, loader: { exported })
        await model.load()
        XCTAssertEqual(model.destinationGroupID, database.id)

        await model.performImport()

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.summary, .init(importedCount: 2, skippedCount: 1, outcome: .saved))
        XCTAssertEqual(session.currentRootGroup?.entries.count, 0)
        let entries = try XCTUnwrap(session.currentRootGroup?.groups.first?.entries)
        XCTAssertEqual(entries.map(\.title).sorted(), ["Card", "Example", "Stored"])
        let kept = try XCTUnwrap(entries.first { $0.title == "Stored" })
        XCTAssertEqual(try kept.password.decrypt(using: key), "old")
        XCTAssertEqual(kept.lastModificationTime, stored.lastModificationTime)
        let card = try XCTUnwrap(entries.first { $0.title == "Card" })
        XCTAssertEqual(card.customFields["CardNumber"], "4111111111111111")
        XCTAssertTrue(card.protectedStringKeys.isSuperset(of: ["CardNumber", "CVV"]))
        XCTAssertNotNil(entries.first { $0.title == "Example" }?.passkeyCredential)
    }

    func testNetworksAndKeysTheDatabaseHoldsAreDuplicatesAndNewOnesAreImported() async throws {
        let key = SymmetricKey(size: .bits256)
        let keys = SSHKeyImportTestKeys.self
        let storedKey = KPEntry(title: "Laptop", attachments: [KPAttachment(name: "id_ed25519", ref: 0)])
        let storedNetwork = KPEntry(title: "Home Wi-Fi", customFields: ["SSID": "Home"], customFieldOrder: ["SSID"])
        let database = KPGroup(name: "Database", entries: [storedKey, storedNetwork])
        let root = KPGroup(name: "Root", groups: [database])
        let pool = BinaryPool(rawFields: [Data([0x01]) + Data(keys.ed25519OpenSSHFile.utf8)])
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, key: key, binaryPool: pool,
                                                                        bundle: Bundle(for: Self.self))
        defer { session.lockRequest(force: true) }
        let exported = batch([], items: [
            ExchangedItem(title: "Home", wifiNetworks: [.init(ssid: "Home", passphrase: "new")]),
            ExchangedItem(title: "Office", wifiNetworks: [.init(ssid: "Office", securityType: "wpa3-personal", passphrase: "office")]),
            ExchangedItem(title: "Laptop", sshKeys: [.init(privateKey: keys.ed25519.pkcs8)]),
            ExchangedItem(title: "Server", sshKeys: [.init(privateKey: keys.p256.pkcs8, comment: "deploy")]),
        ])
        let model = CredentialImportView.makeModel(session: session, loader: { exported })
        await model.load()
        XCTAssertEqual(model.preview?.likelyDuplicateItems, [0, 2])

        await model.performImport()

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.summary, .init(importedCount: 2, skippedCount: 2, outcome: .saved))
        let entries = try XCTUnwrap(session.currentRootGroup?.groups.first?.entries)
        XCTAssertEqual(entries.map(\.title).sorted(), ["Home Wi-Fi", "Laptop", "Office", "Server"])
        let office = try XCTUnwrap(entries.first { $0.title == "Office" })
        XCTAssertEqual(try office.password.decrypt(using: key), "office")
        XCTAssertEqual(office.customFields["SSID"], "Office")
        let server = try XCTUnwrap(entries.first { $0.title == "Server" })
        let attachment = try XCTUnwrap(server.attachments.first)
        XCTAssertEqual(attachment.name, "id_ecdsa")
        let file = try XCTUnwrap(session.attachmentBytes(for: attachment))
        XCTAssertEqual(OpenSSHKeyFile.publicKeyBlob(of: file), keys.p256.publicKeyData)
        XCTAssertEqual(session.credentialImportDuplicateCandidates.wifiNetworkNames.sorted(), ["Home", "Office"])
    }

    // MARK: - Helpers

    private func makeViewModel(
        reader: ExportReader = ExportReader(),
        batch: ExchangedCredentialBatch?,
        existing: Set<PasskeyImport.Identity> = [],
        existingLogins: [PasswordImport.LoginIdentity] = [],
        recorder: ImportRecorder = ImportRecorder()
    ) -> CredentialImportViewModel {
        CredentialImportViewModel(
            destinationGroupID: groupID,
            existingPasskeys: { existing },
            duplicateCandidates: { ItemImportDuplicateCandidates(logins: existingLogins) },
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

    private func batch(_ passkeys: [ExchangedPasskey], items: [ExchangedItem] = []) -> ExchangedCredentialBatch {
        ExchangedCredentialBatch(sourceName: "Other App", passkeys: passkeys, items: items, otherCredentialCount: 0)
    }

    private func login(_ title: String, url: String, userName: String) -> ExchangedItem {
        ExchangedItem(title: title, urls: [url], logins: [.init(userName: userName, password: "pw-\(title)")])
    }
}
