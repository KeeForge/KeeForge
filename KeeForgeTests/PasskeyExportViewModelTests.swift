import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class PasskeyExportViewModelTests: XCTestCase {
    private final class PromptRecorder {
        var reasons: [String] = []
        var error: Error?
    }

    private struct ChannelFailure: Error {}

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard PasskeyExportViewModel.isAvailable else { throw XCTSkip("Credential exchange needs iOS 26 or macOS 26") }
    }

    func testExportAuthenticatesFirstAndHandsOverEveryPasskeyOutsideTheRecycleBin() async throws {
        let prompts = PromptRecorder()
        let fixture = try await makeFixture(prompts: prompts)
        let model = PasskeyExportViewModel(session: fixture.session)
        XCTAssertTrue(model.canExport)
        XCTAssertEqual(model.passkeyCount, 2)

        var promptsBeforeChannel: Int?
        var handedOver: [ExchangedPasskey] = []
        await model.export { passkeys in
            promptsBeforeChannel = prompts.reasons.count
            XCTAssertTrue(model.isExporting)
            handedOver = try await passkeys()
        }

        XCTAssertEqual(promptsBeforeChannel, 1)
        XCTAssertEqual(prompts.reasons.count, 1)
        XCTAssertEqual(Set(handedOver.map(\.credentialID)), Set(fixture.active.map(\.credentialID)))
        XCTAssertFalse(handedOver.contains { $0.credentialID == fixture.recycled.credentialID })
        for passkey in handedOver {
            let original = try XCTUnwrap(fixture.active.first { $0.credentialID == passkey.credentialID })
            XCTAssertEqual(passkey.privateKey, original.privateKey)
        }
        XCTAssertEqual(model.result, .exported(count: 2, unreadableCount: 0))
        XCTAssertFalse(model.isExporting)
    }

    func testWithoutADeviceOwnerCheckNothingIsExported() async throws {
        let prompts = PromptRecorder()
        let fixture = try await makeFixture(prompts: prompts, isAuthenticationAvailable: false)
        let model = PasskeyExportViewModel(session: fixture.session)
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
        let model = PasskeyExportViewModel(session: fixture.session)
        var channelCalls = 0

        await model.export { _ in channelCalls += 1 }

        XCTAssertEqual(prompts.reasons.count, 1)
        XCTAssertEqual(channelCalls, 0)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.isExporting)
    }

    func testALockBeforeTheDestinationIsPickedHandsNothingOver() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder())
        let model = PasskeyExportViewModel(session: fixture.session)
        var handedOver: [ExchangedPasskey]?
        var readError: Error?

        await model.export { passkeys in
            fixture.session.lockRequest(force: true)
            do {
                handedOver = try await passkeys()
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
        let model = PasskeyExportViewModel(session: fixture.session)
        var channelCalls = 0

        XCTAssertFalse(model.canExport)
        await model.export { _ in channelCalls += 1 }

        XCTAssertEqual(channelCalls, 0)
        XCTAssertNil(model.result)
    }

    func testAFailedSystemFlowIsReported() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder())
        let model = PasskeyExportViewModel(session: fixture.session)

        await model.export { passkeys in
            _ = try await passkeys()
            throw ChannelFailure()
        }

        guard case .failed = model.result else { return XCTFail("expected a failure, got \(String(describing: model.result))") }
        XCTAssertFalse(model.isExporting)
    }

    func testAPasskeyThatCannotBeReadIsCountedNotExported() async throws {
        let fixture = try await makeFixture(prompts: PromptRecorder(), unreadable: 1)
        let model = PasskeyExportViewModel(session: fixture.session)
        var handedOver: [ExchangedPasskey] = []

        await model.export { passkeys in handedOver = try await passkeys() }

        XCTAssertEqual(handedOver.count, 2)
        XCTAssertEqual(model.result, .exported(count: 2, unreadableCount: 1))
        let message = try XCTUnwrap(model.result?.message)
        XCTAssertTrue(message.hasPrefix(String(localized: "\(2) passkeys were exported.")))
        XCTAssertTrue(message.hasSuffix(String(localized: "\(1) passkeys could not be read and were not exported.")))
    }

    // MARK: - Helpers

    private struct Fixture {
        let session: DatabaseViewModel
        let active: [ExchangedPasskey]
        let recycled: ExchangedPasskey
    }

    /// Root holds two readable passkeys, a plain login and `unreadable`
    /// passkeys sealed with another key; the recycle bin holds one more passkey.
    private func makeFixture(prompts: PromptRecorder, isAuthenticationAvailable: Bool = true,
                             unreadable: Int = 0) async throws -> Fixture {
        let key = SymmetricKey(size: .bits256)
        let active = [makePasskey(), makePasskey()]
        let recycled = makePasskey()
        let unreadableEntries = try makeEntries(from: (0..<unreadable).map { _ in makePasskey() },
                                                sessionKey: SymmetricKey(size: .bits256))
        let recycleBin = KPGroup(name: "Recycle Bin", entries: try makeEntries(from: [recycled], sessionKey: key))
        let plain = KPEntry(title: "Login", username: "bob", password: try EncryptedValue.encrypt("secret", using: key))
        let root = KPGroup(name: "Root",
                           entries: try makeEntries(from: active, sessionKey: key) + unreadableEntries + [plain],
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
