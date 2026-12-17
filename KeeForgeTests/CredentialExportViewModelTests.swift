import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class CredentialExportViewModelTests: XCTestCase {
    private final class PromptRecorder {
        var reasons: [String] = []
        var error: Error?
    }

    private struct ChannelFailure: Error {}

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard CredentialExportViewModel.isAvailable else { throw XCTSkip("Credential exchange needs iOS 26 or macOS 26") }
    }

    func testExportAuthenticatesFirstAndHandsOverEveryPasskeyOutsideTheRecycleBin() async throws {
        let prompts = PromptRecorder()
        let fixture = try await makeFixture(prompts: prompts)
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        XCTAssertTrue(model.canExport)
        XCTAssertEqual(model.candidateCount, 2)

        var promptsBeforeChannel: Int?
        var handedOver: [ExchangedPasskey] = []
        await model.export { entries in
            promptsBeforeChannel = prompts.reasons.count
            XCTAssertTrue(model.isExporting)
            handedOver = try await entries().compactMap(\.passkey)
        }

        XCTAssertEqual(promptsBeforeChannel, 1)
        XCTAssertEqual(prompts.reasons.count, 1)
        XCTAssertEqual(Set(handedOver.map(\.credentialID)), Set(fixture.active.map(\.credentialID)))
        XCTAssertFalse(handedOver.contains { $0.credentialID == fixture.recycled.credentialID })
        for passkey in handedOver {
            let original = try XCTUnwrap(fixture.active.first { $0.credentialID == passkey.credentialID })
            XCTAssertEqual(passkey.privateKey, original.privateKey)
        }
        XCTAssertEqual(model.result, .exported(.init(exportedCount: 2)))
        XCTAssertFalse(model.isExporting)
    }

    func testWithoutADeviceOwnerCheckNothingIsExported() async throws {
        let prompts = PromptRecorder()
        let fixture = try await makeFixture(prompts: prompts, isAuthenticationAvailable: false)
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        var channelCalls = 0

        await model.export { _ in channelCalls += 1 }

        XCTAssertEqual(channelCalls, 0)
        XCTAssertTrue(prompts.reasons.isEmpty)
        guard case .failed = model.result else { return XCTFail("expected a failure, got \(String(describing: model.result))") }
    }

    func testACancelledAuthenticationEndsTheExportQuietly() async throws {
        let prompts = PromptRecorder()
        prompts.error = CancellationError()
        let fixture = try await makeFixture(prompts: prompts)
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        var channelCalls = 0

        await model.export { _ in channelCalls += 1 }

        XCTAssertEqual(prompts.reasons.count, 1)
        XCTAssertEqual(channelCalls, 0)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.isExporting)
    }

    func testALockBeforeTheDestinationIsPickedHandsNothingOver() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder())
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        var handedOver: [ExportedEntry]?
        var readError: Error?

        await model.export { entries in
            fixture.session.lockRequest(force: true)
            do {
                handedOver = try await entries()
            } catch {
                readError = error
                throw error
            }
        }

        XCTAssertNil(handedOver)
        XCTAssertTrue(readError is CancellationError)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.canExport)
    }

    func testALockedSessionCannotExport() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder())
        fixture.session.lockRequest(force: true)
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        var channelCalls = 0

        XCTAssertFalse(model.canExport)
        await model.export { _ in channelCalls += 1 }

        XCTAssertEqual(channelCalls, 0)
        XCTAssertNil(model.result)
    }

    func testAFailedSystemFlowIsReported() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder())
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)

        await model.export { entries in
            _ = try await entries()
            throw ChannelFailure()
        }

        guard case .failed = model.result else { return XCTFail("expected a failure, got \(String(describing: model.result))") }
        XCTAssertFalse(model.isExporting)
    }

    func testAPasskeyThatCannotBeReadIsCountedNotExported() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder(), unreadable: 1)
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        var handedOver: [ExportedEntry] = []

        await model.export { entries in handedOver = try await entries() }

        XCTAssertEqual(handedOver.count, 2)
        XCTAssertEqual(model.result, .exported(.init(exportedCount: 2, unreadableCount: 1)))
        let message = try XCTUnwrap(model.result?.message)
        XCTAssertTrue(message.hasPrefix(String(localized: "\(2) entries were exported.")))
        XCTAssertTrue(message.hasSuffix(String(localized: "\(1) entries could not be read and were not exported.")))
    }

    func testAnExportWhoseEveryEntryIsSkippedHandsNothingOverAndSaysWhy() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder(), readable: 0, unreadable: 1)
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        XCTAssertTrue(model.canExport)
        var handedOver: [ExportedEntry]?
        var readError: Error?

        await model.export { entries in
            do {
                handedOver = try await entries()
            } catch {
                readError = error
                throw error
            }
        }

        XCTAssertNil(handedOver)
        XCTAssertNotNil(readError)
        guard case .failed(let message) = model.result else { return XCTFail("expected a failure, got \(String(describing: model.result))") }
        XCTAssertEqual(message, String(localized: "Nothing was exported.") + " "
            + String(localized: "\(1) entries could not be read and were not exported."))
        XCTAssertFalse(model.isExporting)
    }

    func testAFullExportHandsOverEveryEntryOutsideTheRecycleBinWithItsSecrets() async throws {
        let prompts = PromptRecorder()
        let fixture = try await makeFixture(prompts: prompts, withReference: true)
        let model = CredentialExportViewModel(session: fixture.session, scope: .everything)
        XCTAssertEqual(model.candidateCount, 4)
        XCTAssertEqual(model.confirmationButtonTitle, String(localized: "Export \(4) Entries"))

        var handedOver: [ExportedEntry] = []
        await model.export { entries in handedOver = try await entries() }

        XCTAssertEqual(prompts.reasons.count, 1)
        XCTAssertEqual(Set(handedOver.compactMap(\.passkey?.credentialID)), Set(fixture.active.map(\.credentialID)))
        XCTAssertEqual(handedOver.first { $0.item.title == "Login" }?.item.logins, [.init(userName: "bob", password: "secret")])
        XCTAssertFalse(handedOver.contains { $0.item.title == "Linked" }, "a field reference is not resolved")
        XCTAssertFalse(handedOver.contains { $0.passkey?.credentialID == fixture.recycled.credentialID })
        XCTAssertFalse(handedOver.contains { $0.item.title == "Deleted Login" })
        XCTAssertEqual(model.result, .exported(.init(exportedCount: 3, fieldReferenceCount: 1)))
        let message = try XCTUnwrap(model.result?.message)
        XCTAssertTrue(message.hasSuffix(String(localized: "\(1) entries contain a field reference ({REF:…}) and were not exported.")))
    }

    func testAnExportOnlyOfPasskeysLeavesTheOtherEntriesOut() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder())
        let model = CredentialExportViewModel(session: fixture.session, scope: .passkeys)
        var handedOver: [ExportedEntry] = []

        await model.export { entries in handedOver = try await entries() }

        XCTAssertEqual(handedOver.count, 2)
        XCTAssertTrue(handedOver.allSatisfy { $0.passkey != nil && $0.item == ExchangedItem(title: "Example") })
    }

    // MARK: - Helpers

    private struct Fixture {
        let session: DatabaseViewModel
        let active: [ExchangedPasskey]
        let recycled: ExchangedPasskey
    }

    /// Root holds `readable` passkeys, a plain login, `unreadable` passkeys
    /// sealed with another key and, `withReference`, a login whose password is a
    /// field reference; the recycle bin holds one more passkey and a login.
    private func makeFixture(prompts: PromptRecorder, isAuthenticationAvailable: Bool = true,
                             readable: Int = 2, unreadable: Int = 0, withReference: Bool = false) async throws -> Fixture {
        let key = SymmetricKey(size: .bits256)
        let active = (0..<readable).map { _ in makePasskey() }
        let recycled = makePasskey()
        let unreadableEntries = try makeEntries(from: (0..<unreadable).map { _ in makePasskey() },
                                                sessionKey: SymmetricKey(size: .bits256))
        let deletedLogin = KPEntry(title: "Deleted Login", username: "eve", password: try EncryptedValue.encrypt("old", using: key))
        let recycleBin = KPGroup(name: "Recycle Bin",
                                 entries: try makeEntries(from: [recycled], sessionKey: key) + [deletedLogin])
        let plain = KPEntry(title: "Login", username: "bob", password: try EncryptedValue.encrypt("secret", using: key))
        let linked = KPEntry(title: "Linked", username: "bob",
                             password: try EncryptedValue.encrypt("{REF:P@I:\(deletedLogin.id.uuidString.replacingOccurrences(of: "-", with: ""))}", using: key))
        let root = KPGroup(name: "Root",
                           entries: try makeEntries(from: active, sessionKey: key) + unreadableEntries + [plain]
                               + (withReference ? [linked] : []),
                           groups: [recycleBin], recycleBinUUID: recycleBin.id)
        let gate = SecretAccessGate(
            isAuthenticationAvailable: { isAuthenticationAvailable },
            prompt: { reason in
                prompts.reasons.append(reason)
                if let error = prompts.error { throw error }
            }
        )
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, key: key, secretAccess: gate,
                                                                        bundle: Bundle(for: Self.self))
        XCTAssertEqual(session.state, .unlocked)
        addTeardownBlock { @MainActor in session.lockRequest(force: true) }
        return Fixture(session: session, active: active, recycled: recycled)
    }

    private func makePasskey() -> ExchangedPasskey {
        ExchangedPasskey(
            itemTitle: "Example", relyingPartyID: "example.com", userName: "alice", userDisplayName: "Alice",
            credentialID: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
            userHandle: Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            privateKey: P256.Signing.PrivateKey().derRepresentation
        )
    }

    /// The entries the import's save path builds from these passkeys.
    private func makeEntries(from passkeys: [ExchangedPasskey], sessionKey: SymmetricKey) throws -> [KPEntry] {
        let batch = ExchangedCredentialBatch(sourceName: "Other App", passkeys: passkeys, items: [], otherCredentialCount: 0)
        let drafts = PasskeyImport.preview(of: batch, existing: []).items.map(\.draft)
        XCTAssertEqual(drafts.count, passkeys.count)
        let root = KPGroup(name: "Root")
        return try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey)
            .creatingEntries(drafts, inGroup: root.id)
            .rootGroup.entries
    }
}
