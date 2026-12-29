import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class EntryMergeViewModelTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)

    func testTargetsListMatchesFirstAndOmitPasskeyAndRecycledEntries() async throws {
        let source = try entry("Example Passkey", passkeyFor: "example.com")
        let sameSite = try entry("Shop", url: "https://login.example.com")
        let sameTitle = try entry("example passkey")
        let other = try entry("Bank", url: "https://bank.test")
        let ownPasskey = try entry("Example", url: "https://example.com", passkeyFor: "example.com")
        let gone = try entry("Gone", url: "https://example.com")
        let session = try await makeSession([other, sameTitle, source, ownPasskey, sameSite], recycled: [gone])
        let model = EntryMergeViewModel(sourceID: source.id, session: session)
        XCTAssertFalse(model.hasLoadedTargets)
        await model.loadTargets()
        XCTAssertTrue(model.hasLoadedTargets)

        XCTAssertEqual(model.targets.suggested.map(\.id), [sameSite.id, sameTitle.id])
        XCTAssertEqual(model.targets.others.map(\.id), [other.id])
        XCTAssertTrue(model.omitsPasskeyEntries)

        model.searchText = "ban"
        XCTAssertEqual(model.targets.suggested.map(\.id), [])
        XCTAssertEqual(model.targets.others.map(\.id), [other.id])
        model.searchText = " "
        XCTAssertEqual(model.targets.suggested.count, 2)

        let plain = EntryMergeViewModel(sourceID: other.id, session: session)
        await plain.loadTargets()
        XCTAssertTrue((plain.targets.suggested + plain.targets.others).contains { $0.id == ownPasskey.id },
                      "Only a source with a passkey leaves passkey entries out")
        XCTAssertFalse(plain.omitsPasskeyEntries)
    }

    func testMergeSavesOnceAndMovesTheSelection() async throws {
        let source = try entry("Passkey", passkeyFor: "example.com")
        let target = try entry("Login", username: "ada", password: "one")
        let session = try await makeSession([source, target])
        session.workspace.selectedEntryID = source.id
        let model = EntryMergeViewModel(sourceID: source.id, session: session)
        XCTAssertFalse(model.canMerge, "No target yet")

        model.pickedID = target.id
        XCTAssertEqual(model.conflicts, [.title])
        XCTAssertEqual(model.additions, [.passkey])
        XCTAssertTrue(model.keepsTargetVersion)
        XCTAssertTrue(model.canMerge)
        XCTAssertFalse(session.isDirty, "A preview stages nothing")
        XCTAssertTrue(model.merge())

        XCTAssertEqual(session.workspace.selectedEntryID, target.id)
        XCTAssertNotNil(session.entry(withID: target.id)?.passkeyCredential)
        XCTAssertTrue(session.isEntryInRecycleBin(entryID: source.id))
        XCTAssertFalse(model.canMerge, "The source is recycled now")
    }

    func testChoicesUpdateThePreviewAndResetWithTheTarget() async throws {
        let source = try entry("A", username: "ada", password: "one")
        let target = try entry("B", username: "bob", password: "two")
        let other = try entry("C", username: "cleo", password: "three")
        let session = try await makeSession([source, target, other])
        let model = EntryMergeViewModel(sourceID: source.id, session: session)
        model.pickedID = target.id
        XCTAssertEqual(model.conflicts, [.title, .username, .password])
        model.choose(.source, for: .username)
        XCTAssertEqual(model.additions, [], "A chosen field is not listed again")
        model.choose(.source, for: .title)
        model.pickedID = other.id
        XCTAssertEqual(model.takingFromSource, [])
        model.choose(.source, for: .username)
        XCTAssertTrue(model.merge())
        XCTAssertEqual(session.entry(withID: other.id)?.username, "ada")
        XCTAssertEqual(session.entry(withID: other.id)?.title, "C", "The choice made for the first target is gone")
    }

    func testSwappingKeepsTheOtherEntryAndTheValuesTheUserTook() async throws {
        let source = try entry("A", username: "ada", password: "one")
        let picked = try entry("B", username: "bob", password: "two", passkeyFor: "example.com")
        let session = try await makeSession([source, picked])
        let model = EntryMergeViewModel(sourceID: source.id, session: session)
        model.swapEntries()
        XCTAssertEqual(model.sourceID, source.id, "Nothing to swap before a pick")
        XCTAssertNil(model.targetID)
        model.pickedID = picked.id
        model.choose(.source, for: .password)

        model.swapEntries()
        XCTAssertEqual(model.pickedID, picked.id, "The review stays open")
        XCTAssertEqual([model.sourceID, model.targetID], [picked.id, source.id])
        XCTAssertEqual(model.choice(for: .password), .target, "The password taken from A is A's own now")
        XCTAssertEqual(model.additions, [.passkey])

        model.pickedID = nil
        XCTAssertEqual(model.sourceID, source.id, "Going back returns to the entry the merge started from")
        XCTAssertNil(model.targetID)
        model.pickedID = picked.id
        XCTAssertEqual(model.targetID, picked.id)
        model.swapEntries()
        XCTAssertTrue(model.merge())
        let kept = try XCTUnwrap(session.entry(withID: source.id))
        XCTAssertEqual([kept.title, kept.username], ["A", "ada"])
        XCTAssertEqual(session.resolvedPassword(for: kept), "one")
        XCTAssertNotNil(kept.passkeyCredential)
        XCTAssertTrue(session.isEntryInRecycleBin(entryID: picked.id))
    }

    func testPasswordsStayConcealedUntilTheDeviceOwnerGateAllowsThem() async throws {
        let harness = SecretAccessGateHarness(gracePeriod: .alwaysAsk)
        let source = try entry("A", password: "one")
        let target = try entry("A", password: "two")
        let session = try await makeSession([source, target], secretAccess: harness.gate)
        let model = EntryMergeViewModel(sourceID: source.id, session: session)
        model.pickedID = target.id
        XCTAssertTrue(model.hasConcealableValues)
        XCTAssertNil(model.value(of: .password, on: .source))

        harness.promptSucceeds = false
        await model.toggleProtectedValues()?.value
        XCTAssertNil(model.value(of: .password, on: .source), "A cancelled prompt shows nothing")

        harness.promptSucceeds = true
        await model.toggleProtectedValues()?.value
        XCTAssertEqual(model.value(of: .password, on: .source), "one")
        XCTAssertEqual(model.value(of: .password, on: .target), "two")

        model.toggleProtectedValues()
        XCTAssertNil(model.value(of: .password, on: .target))
        await model.toggleProtectedValues()?.value
        model.pickedID = nil
        XCTAssertFalse(model.showsProtectedValues, "Leaving the review conceals again")

        model.pickedID = target.id
        await model.toggleProtectedValues()?.value
        XCTAssertTrue(model.showsProtectedValues)
        session.lockRequest(force: true)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        XCTAssertFalse(model.showsProtectedValues, "A reveal ends with the unlock it was granted in")

        harness.duringPrompt = { session.lockRequest(force: true) }
        await model.toggleProtectedValues()?.value
        XCTAssertFalse(model.showsProtectedValues, "A lock during the prompt cancels the reveal")
        XCTAssertFalse(model.canMerge)
        XCTAssertFalse(model.merge())
    }

    func testAReadOnlySessionOffersNoMergeAndRefusesOne() async throws {
        let source = try entry("A")
        let target = try entry("B")
        let session = try await makeSession([source, target])
        XCTAssertTrue(EntryRowActions(entryID: source.id, session: session).canMerge)
        XCTAssertThrowsError(try session.mergeEntry(sourceID: source.id, into: source.id, takingFromSource: []))
        XCTAssertFalse(session.isDirty)
        let recycled = try await makeSession([target], recycled: [source])
        XCTAssertFalse(EntryRowActions(entryID: source.id, session: recycled).canMerge)
        let model = EntryMergeViewModel(sourceID: source.id, session: session)
        await model.loadTargets()
        XCTAssertEqual(model.targets.others.map(\.id), [target.id])
        model.pickedID = target.id
        let lateModel = EntryMergeViewModel(sourceID: source.id, session: session)
        let lateLoad = Task { await lateModel.loadTargets() }
        await Task.yield()
        session.lockRequest(force: true)
        await lateLoad.value
        XCTAssertFalse(lateModel.hasTargets, "A list that finishes after a lock is dropped")
        XCTAssertFalse(EntryRowActions(entryID: source.id, session: session).canMerge)
        XCTAssertFalse(model.canMerge)
        XCTAssertTrue(model.targets.suggested.isEmpty && model.targets.others.isEmpty, "A lock leaves no entry behind")
        model.searchText = "B"
        XCTAssertTrue(model.targets.others.isEmpty)
    }

    // MARK: - Helpers

    private func entry(_ title: String, username: String = "", password: String = "", url: String = "", passkeyFor site: String? = nil) throws -> KPEntry {
        KPEntry(
            title: title, username: username, password: try EncryptedValue.encrypt(password, using: key), url: url,
            customFields: site.map { [
                PasskeyCredential.credentialIDKey: UUID().uuidString, PasskeyCredential.relyingPartyKey: $0,
                PasskeyCredential.usernameKey: "ada", PasskeyCredential.userHandleKey: "handle",
            ] } ?? [:],
            passkeyPrivateKey: try site.map { _ in try EncryptedValue.encrypt("pem", using: key) }
        )
    }

    private func makeSession(_ entries: [KPEntry], recycled: [KPEntry] = [], secretAccess: SecretAccessGate = SecretAccessGate()) async throws
        -> DatabaseViewModel {
        let bin = KPGroup(name: "Recycle Bin", entries: recycled)
        let root = KPGroup(name: "Root", groups: [KPGroup(name: "Work", entries: entries), bin], recycleBinUUID: bin.id)
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, key: key, secretAccess: secretAccess, bundle: Bundle(for: Self.self))
        addTeardownBlock { @MainActor in session.lockRequest(force: true) }
        return session
    }
}
