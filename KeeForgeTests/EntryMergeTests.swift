import CryptoKit
import KDBXKit
import KDBXXML
import XCTest
@testable import KeeForge

/// The rules in `EntryMerge` and the `.mergeEntry` draft edit that applies them.
final class EntryMergeTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)

    // MARK: - Passkeys

    func testPasskeyMovesWithItsLegacyFieldsProtectionAndKey() throws {
        let source = try entry("Passkey only", customFields: [
            PasskeyCredential.legacyCredentialIDKey: "credential",
            PasskeyCredential.relyingPartyKey: "example.com",
            PasskeyCredential.legacyUsernameKey: "ada",
            PasskeyCredential.userHandleKey: "handle",
        ], passkeyPEM: "pem", protected: [PasskeyCredential.privateKeyPEMKey, PasskeyCredential.userHandleKey])
        let target = try entry("Login", username: "ada", password: "secret")

        let merge = try merge(source, into: target)

        let passkey = try XCTUnwrap(merge.merged.passkeyCredential)
        XCTAssertEqual(passkey.credentialID, "credential")
        XCTAssertEqual(passkey.username, "ada")
        XCTAssertEqual(try passkey.privateKeyPEM(using: key), "pem")
        XCTAssertEqual(merge.merged.customFields[PasskeyCredential.legacyCredentialIDKey], "credential")
        XCTAssertNil(merge.merged.customFields[PasskeyCredential.credentialIDKey], "Fields keep the names they had")
        XCTAssertTrue(merge.merged.protectedStringKeys.isSuperset(of: [PasskeyCredential.privateKeyPEMKey, PasskeyCredential.userHandleKey]))
        XCTAssertEqual(try password(merge.merged), "secret")
        XCTAssertEqual(merge.additions, [.passkey])
        XCTAssertEqual(merge.conflicts, [.title])
    }

    func testTwoDifferentPasskeysAreRefusedAndTheSameOneIsNot() throws {
        let fields = [
            PasskeyCredential.credentialIDKey: "one", PasskeyCredential.relyingPartyKey: "example.com",
            PasskeyCredential.usernameKey: "ada", PasskeyCredential.userHandleKey: "handle",
        ]
        let source = try entry("A", customFields: fields, passkeyPEM: "pem")
        let copy = try entry("A", customFields: fields, passkeyPEM: "pem")
        let otherPasskey = try entry("A", customFields: fields.merging([PasskeyCredential.credentialIDKey: "two"]) { $1 }, passkeyPEM: "pem")
        let keyless = try entry("A", customFields: fields)
        let keylessCopy = try entry("A", customFields: fields)
        let incomplete = try entry("A", customFields: [PasskeyCredential.usernameKey: "ada"])

        XCTAssertNoThrow(try merge(source, into: copy))
        for target in [otherPasskey, keyless, incomplete] {
            XCTAssertThrowsError(try merge(source, into: target)) {
                XCTAssertEqual($0 as? EntryMerge.MergeError, .bothHavePasskeys)
            }
        }
        XCTAssertThrowsError(try merge(keyless, into: keylessCopy), "Without a key the ID proves nothing")
        XCTAssertNoThrow(try merge(try entry("No passkey"), into: source))
        XCTAssertThrowsError(try merge(source, into: source)) { XCTAssertEqual($0 as? EntryMerge.MergeError, .sameEntry) }
    }

    // MARK: - Single values

    func testEmptyFieldsFillAndDifferingOnesFollowTheChoice() throws {
        let source = try entry("Example", username: "ada", password: "new", protected: ["UserName"])
        let empty = try entry("Example")
        let filled = try merge(source, into: empty)
        XCTAssertEqual(filled.merged.username, "ada")
        XCTAssertTrue(filled.merged.protectedStringKeys.contains("UserName"))
        XCTAssertEqual(try password(filled.merged), "new")
        XCTAssertEqual(filled.conflicts, [])
        XCTAssertEqual(filled.additions, [.username, .password])

        let target = try entry("Example", username: "bob", password: "old")
        let kept = try merge(source, into: target)
        XCTAssertEqual(kept.conflicts, [.username, .password])
        XCTAssertEqual(kept.merged.username, "bob")
        XCTAssertEqual(try password(kept.merged), "old")
        XCTAssertEqual(kept.additions, [])

        let taken = try merge(source, into: target, taking: [.password])
        XCTAssertEqual(taken.conflicts, [.username, .password], "Choosing a side does not hide the choice")
        XCTAssertEqual(taken.merged.username, "bob")
        XCTAssertEqual(try password(taken.merged), "new")
        XCTAssertEqual(taken.merged.id, target.id)
    }

    func testExpiryFollowsTheChosenPassword() throws {
        let sourceDate = Date(timeIntervalSince1970: 1_900_000_000)
        let targetDate = Date(timeIntervalSince1970: 1_950_000_000)
        let source = EntryExpiryXML.entry(try entry("A", password: "new"), expiring: .at(sourceDate))
        let target = EntryExpiryXML.entry(try entry("A", password: "old"), expiring: .at(targetDate))

        XCTAssertEqual(try merge(source, into: target).merged.enabledExpiryTime, targetDate)
        XCTAssertEqual(try merge(source, into: target, taking: [.password]).merged.enabledExpiryTime, sourceDate)
        XCTAssertNil(try merge(try entry("A", password: "new"), into: target, taking: [.password]).merged.enabledExpiryTime,
                     "The old password's date must not expire the new one")
        XCTAssertEqual(try merge(source, into: try entry("A")).merged.enabledExpiryTime, sourceDate)
    }

    func testAReferenceToTheOtherEntryNeverWins() throws {
        let source = try entry("A", username: "ada", password: "secret")
        let reference = "{REF:P@I:\(source.id.uuidString.replacingOccurrences(of: "-", with: ""))}"
        let target = try entry("A", username: "ada", password: reference)
        let merged = try merge(source, into: target)
        XCTAssertEqual(try password(merged.merged), "secret", "The reference would point into the recycle bin")
        XCTAssertEqual(merged.conflicts, [])

        let reversed = try merge(target, into: source, taking: [.password])
        XCTAssertEqual(try password(reversed.merged), "secret", "The reference would point at itself")
        XCTAssertEqual(reversed.conflicts, [])
    }

    func testASelfReferenceFoundByTextIsRemovedAndTheRestOfTheNotesStays() throws {
        let target = try entry("Shop login", username: "ada", url: "https://shop.test", notes: "Kept")
        let source = try entry("Other", username: "{REF:U@T:Shop}", url: "{REF:A@T:Shop}", notes: "{REF:N@T:Shop}")
        let merged = try merge(source, into: target)
        XCTAssertEqual(merged.merged.notes, "Kept")
        XCTAssertEqual(merged.merged.username, "ada")
        XCTAssertEqual(merged.merged.url, "https://shop.test")
        XCTAssertEqual(merged.conflicts, [.title])
        XCTAssertEqual(merged.additions, [])

        let mixed = try entry("Shop login", notes: "PIN 1234, user {REF:U@T:Shop}, {REF:N@T:Shop}")
        XCTAssertEqual(try merge(mixed, into: target).merged.notes, "Kept\n\nPIN 1234, user {REF:U@T:Shop}, ",
                       "Only the circular reference goes, and none is flattened")

        let pointsAtSource = try entry("Shop login", notes: "Mine {REF:N@T:Other}")
        XCTAssertEqual(try merge(try entry("Other", notes: "Theirs"), into: pointsAtSource).merged.notes, "Mine \n\nTheirs")

        let earlier = try entry("Shop archive", notes: "Elsewhere")
        XCTAssertEqual(try merge(source, into: target, among: [earlier, target, source]).merged.notes, "Kept\n\n{REF:N@T:Shop}",
                       "The first match is another entry, so the reference is not circular")
    }

    // MARK: - Verification codes

    func testVerificationCodeMovesAndEqualCodesInAnotherSpellingAreNoConflict() throws {
        let uri = "otpauth://totp/A?secret=JBSWY3DPEHPK3PXP"
        let source = try entry("A", totp: totp("JBSWY3DPEHPK3PXP"), otpURL: uri, protected: ["otp"])
        let moved = try merge(source, into: try entry("A"))
        XCTAssertEqual(moved.merged.otpURL, uri)
        XCTAssertTrue(moved.merged.protectedStringKeys.contains("otp"))
        XCTAssertEqual(moved.additions, [.verificationCode])

        let sameCode = try merge(source, into: try entry("A", totp: totp("jbsw y3dp ehpk 3pxp")))
        XCTAssertEqual(sameCode.conflicts, [])
        XCTAssertNil(sameCode.merged.otpURL)

        let other = try entry("A", totp: totp("GEZDGNBVGY3TQOJQ"))
        XCTAssertEqual(try merge(source, into: other).conflicts, [.verificationCode])
        XCTAssertNil(try merge(source, into: other).merged.otpURL)
        XCTAssertEqual(try merge(source, into: other, taking: [.verificationCode]).merged.otpURL, uri)
    }

    func testAKeeOTPFieldDoesNotOverwriteACustomFieldOfTheSameName() throws {
        let config = TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DP", using: key),
                                keeOTPSource: KeeOTPSource(fieldName: "OTP", rawQuery: "key=JBSWY3DP"))
        let target = try entry("A", customFields: ["OTP": "backup codes"], protected: ["OTP"])
        let merged = try merge(try entry("A", totp: config), into: target).merged
        XCTAssertEqual(merged.totpConfig?.keeOTPSource?.fieldName, "OTP")
        XCTAssertNil(merged.customFields["OTP"])
        XCTAssertEqual(merged.customFields["OTP (2)"], "backup codes")
        XCTAssertTrue(merged.protectedStringKeys.contains("OTP (2)"))
    }

    // MARK: - Fields that keep both

    func testNotesWebsitesFieldsAndTagsKeepBothSides() throws {
        let source = try entry(
            "A", url: "https://login.example.com", notes: "Second", tags: ["Work", "new"],
            customFields: ["KP2A_URL": "https://EXAMPLE.com/", "KP2A_URL_1": "https://shop.example.com", "PIN": "1234", "Same": "x", "Own": "y"],
            order: ["PIN", "Same", "Own"], protected: ["PIN"]
        )
        let target = try entry(
            "A", url: "https://example.com", notes: "First", tags: ["work"],
            customFields: ["KP2A_URL_1": "https://a.example.com", "PIN": "9999", "Same": "x"], order: ["PIN", "Same"]
        )
        let merge = try merge(source, into: target)
        XCTAssertEqual(merge.merged.url, "https://example.com")
        XCTAssertEqual(merge.merged.notes, "First\n\nSecond")
        XCTAssertEqual(merge.merged.tags, ["work", "new"])
        XCTAssertEqual(merge.merged.customFields, [
            "KP2A_URL_1": "https://a.example.com", "KP2A_URL_2": "https://login.example.com", "KP2A_URL_3": "https://shop.example.com",
            "PIN": "9999", "PIN (2)": "1234", "Same": "x", "Own": "y",
        ])
        XCTAssertTrue(merge.merged.protectedStringKeys.contains("PIN (2)"))
        XCTAssertFalse(merge.merged.protectedStringKeys.contains("PIN"))
        XCTAssertEqual(merge.additions, [.notes, .websites(2), .customFields(2), .tags(1)])

        let again = try self.merge(source, into: merge.merged)
        XCTAssertFalse(again.additions.contains(.notes))
        XCTAssertFalse(again.additions.contains(.websites(1)))
    }

    func testAttachmentsShareThePoolAndKeepBothFilesOfOneName() throws {
        let pool = [Data([0, 1]), Data([0, 2]), Data([1, 1])]
        var source = try entry("A")
        source.attachments = [KPAttachment(name: "a.txt", ref: 1), KPAttachment(name: "same.txt", ref: 2), KPAttachment(name: "b", ref: 1)]
        var target = try entry("A")
        target.attachments = [KPAttachment(name: "a.txt", ref: 0), KPAttachment(name: "same.txt", ref: 0)]
        let merge = try EntryMerge(source: source, target: target, entries: [target, source], binaryPoolFields: pool, sessionKey: key)
        XCTAssertEqual(merge.merged.attachments.map(\.name), ["a.txt", "same.txt", "a (2).txt", "b"])
        XCTAssertEqual(merge.merged.attachments.map(\.ref), [0, 0, 1, 1])
        XCTAssertEqual(merge.additions, [.attachments(2)])
    }

    // MARK: - The draft edit

    func testMergeEditUpdatesTheTargetAndRecyclesTheSourceTogether() throws {
        let fixture = try makeDraft()
        let merged = try fixture.draft.apply(.mergeEntry(sourceID: fixture.source.id, targetID: fixture.target.id, takingFromSource: []))

        XCTAssertEqual(merged.pendingEdits.count, 1, "One edit, so neither half can be saved alone")
        let binID = try XCTUnwrap(merged.meta.recycleBinUUID)
        let bin = try XCTUnwrap(merged.rootGroup.group(binID))
        XCTAssertEqual(bin.entries.map(\.id), [fixture.source.id])
        XCTAssertNotNil(bin.entries.first?.passkeyPrivateKey, "The recycled entry is whole")

        let work = try XCTUnwrap(merged.rootGroup.group(workID))
        XCTAssertEqual(work.entries.map(\.id), [fixture.target.id])
        let target = work.entries[0]
        XCTAssertNotNil(target.passkeyPrivateKey)
        XCTAssertGreaterThan(try XCTUnwrap(target.lastModificationTime), try XCTUnwrap(fixture.target.lastModificationTime))
        XCTAssertEqual(Set(target.history.map(\.title)), ["Login", "Old login"])
        XCTAssertEqual(target.history.count, 2)
        XCTAssertEqual(Set(target.history.map(\.id)), [target.id], "KDBX history shares its entry's UUID")
        XCTAssertTrue(target.history.allSatisfy { $0.passkeyPrivateKey == nil })
        XCTAssertTrue(target.history.allSatisfy(\.history.isEmpty))

        let replayed = try fixture.draft.apply(try XCTUnwrap(merged.pendingEdits.first))
        XCTAssertEqual(replayed.rootGroup.allEntries.count, merged.rootGroup.allEntries.count)
    }

    func testTheTargetsPreviousVersionFollowsTheHistoryLimit() throws {
        for (limit, titles) in [(2, ["Login", "Old login"]), (1, ["Login"]), (0, [])] as [(Int, Set<String>)] {
            let fixture = try makeDraft(historyMaxItems: limit)
            let merged = try fixture.draft.apply(.mergeEntry(sourceID: fixture.source.id, targetID: fixture.target.id, takingFromSource: []))
            let target = try XCTUnwrap(merged.rootGroup.allEntries.first { $0.id == fixture.target.id })
            XCTAssertEqual(Set(target.history.map(\.title)), titles, "limit \(limit)")
        }
    }

    func testRecycledAndMissingEntriesAreRefused() throws {
        let fixture = try makeDraft()
        let recycled = try fixture.draft.apply(.deleteEntry(entryID: fixture.source.id, sendToRecycleBin: true))
        for (source, target) in [(fixture.source.id, fixture.target.id), (fixture.target.id, fixture.source.id)] {
            XCTAssertThrowsError(try recycled.apply(.mergeEntry(sourceID: source, targetID: target, takingFromSource: []))) {
                XCTAssertEqual($0 as? EntryMerge.MergeError, .recycledEntry)
            }
        }
        let missing = UUID()
        XCTAssertThrowsError(try fixture.draft.apply(.mergeEntry(sourceID: missing, targetID: fixture.target.id, takingFromSource: []))) {
            XCTAssertEqual($0 as? DatabaseDraft.DraftError, .entryNotFound(missing))
        }
    }

    // MARK: - Syncing with a copy from before the merge

    func testSyncingWithTheOldTwoEntryCopyNeitherDuplicatesNorDropsThePasskey() throws {
        let fixture = try makeDraft()
        let old = KDBXMerger.Side(rootGroup: fixture.draft.rootGroup, meta: fixture.draft.meta)
        let mergedDraft = try fixture.draft.apply(.mergeEntry(sourceID: fixture.source.id, targetID: fixture.target.id, takingFromSource: []))
        let new = KDBXMerger.Side(rootGroup: mergedDraft.rootGroup, meta: mergedDraft.meta)

        for (local, remote) in [(new, old), (old, new)] {
            let result = try sync(local, remote)
            XCTAssertEqual(result.rootGroup.allEntries.count, 2)
            let live = try liveEntries(result)
            XCTAssertEqual(live.map(\.id), [fixture.target.id])
            XCTAssertEqual(try live[0].passkeyPrivateKey?.decrypt(using: key), "pem")
        }
    }

    func testAnEditOnTheOldCopyKeepsAMovedPasskey() throws {
        let fixture = try makeDraft()
        let mergedDraft = try fixture.draft.apply(.mergeEntry(sourceID: fixture.source.id, targetID: fixture.target.id, takingFromSource: []))
        var edited = fixture.target
        edited.history.append(fixture.target.cloneForHistory())
        edited.notes = "Edited elsewhere"
        edited.lastModificationTime = Date.now.addingTimeInterval(60)
        let remote = try makeDraft(source: fixture.source, target: edited).draft
        let new = KDBXMerger.Side(rootGroup: mergedDraft.rootGroup, meta: mergedDraft.meta)
        let old = KDBXMerger.Side(rootGroup: remote.rootGroup, meta: remote.meta)

        for (local, other) in [(new, old), (old, new)] {
            let live = try liveEntries(try sync(local, other))
            XCTAssertEqual(live.map(\.id), [fixture.target.id])
            XCTAssertEqual(live[0].notes, "Edited elsewhere")
            XCTAssertEqual(try live[0].passkeyPrivateKey?.decrypt(using: key), "pem")
        }
    }

    func testWhenAnEditOnTheOldCopyWinsTheMergedStateStaysInHistory() throws {
        let fixture = try makeDraft(source: try entry("Login", password: "other", notes: "From the source"), target: try entry("Login", password: "one"))
        let mergedDraft = try fixture.draft.apply(.mergeEntry(sourceID: fixture.source.id, targetID: fixture.target.id, takingFromSource: [.password]))
        var edited = fixture.target
        edited.username = "edited"
        edited.lastModificationTime = Date.now.addingTimeInterval(60)
        let remote = try makeDraft(source: fixture.source, target: edited).draft
        let result = try sync(.init(rootGroup: mergedDraft.rootGroup, meta: mergedDraft.meta), .init(rootGroup: remote.rootGroup, meta: remote.meta))

        let target = try XCTUnwrap(result.rootGroup.allEntries.first { $0.id == fixture.target.id })
        XCTAssertEqual(target.username, "edited", "Sync is newest-wins per entry")
        XCTAssertTrue(target.history.contains { $0.notes == "From the source" })
        XCTAssertNotNil(result.rootGroup.allEntries.first { $0.id == fixture.source.id })
    }

    // MARK: - Helpers

    private func merge(_ source: KPEntry, into target: KPEntry, taking: Set<EntryMergeField> = [], among entries: [KPEntry]? = nil) throws
        -> EntryMerge {
        try EntryMerge(source: source, target: target, entries: entries ?? [target, source], takingFromSource: taking, sessionKey: key)
    }

    private func password(_ entry: KPEntry) throws -> String {
        try entry.password.decrypt(using: key)
    }

    private func totp(_ secret: String) throws -> TOTPConfig {
        TOTPConfig(secret: try EncryptedValue.encrypt(secret, using: key))
    }

    private func entry(
        _ title: String, username: String = "", password: String = "", url: String = "", notes: String = "", tags: [String] = [],
        customFields: [String: String] = [:], order: [String] = [], passkeyPEM: String? = nil, totp: TOTPConfig? = nil,
        otpURL: String? = nil, protected: Set<String> = []
    ) throws -> KPEntry {
        KPEntry(
            title: title, username: username, password: try EncryptedValue.encrypt(password, using: key), url: url, notes: notes, tags: tags,
            customFields: customFields, customFieldOrder: order,
            passkeyPrivateKey: try passkeyPEM.map { try EncryptedValue.encrypt($0, using: key) }, totpConfig: totp, otpURL: otpURL,
            lastModificationTime: Date(timeIntervalSince1970: 1_700_000_000), protectedStringKeys: protected
        )
    }

    private func makeDraft(historyMaxItems: Int? = nil) throws -> (draft: DatabaseDraft, source: KPEntry, target: KPEntry) {
        let source = try entry("Passkey", customFields: [
            PasskeyCredential.credentialIDKey: "credential", PasskeyCredential.relyingPartyKey: "example.com",
            PasskeyCredential.usernameKey: "ada", PasskeyCredential.userHandleKey: "handle",
        ], passkeyPEM: "pem")
        var target = try entry("Login", username: "ada", password: "secret")
        var old = try entry("Old login")
        old.id = target.id
        old.lastModificationTime = Date(timeIntervalSince1970: 1_600_000_000)
        target.history = [old]
        return try makeDraft(source: source, target: target, historyMaxItems: historyMaxItems)
    }

    private let rootID = UUID(), workID = UUID(), otherID = UUID()

    private func makeDraft(source: KPEntry, target: KPEntry, historyMaxItems: Int? = nil) throws
        -> (draft: DatabaseDraft, source: KPEntry, target: KPEntry) {
        let root = KPGroup(id: rootID, name: "Root", groups: [
            KPGroup(id: workID, name: "Work", entries: [target]), KPGroup(id: otherID, name: "Other", entries: [source]),
        ])
        var meta = KPMeta()
        if let historyMaxItems { meta.historyMaxItems = historyMaxItems }
        return (DatabaseDraft(rootGroup: root, meta: meta, sessionKey: key), source, target)
    }

    private func sync(_ local: KDBXMerger.Side, _ remote: KDBXMerger.Side) throws -> KDBXMerger.Merged {
        guard case .merged(let result) = try KDBXMerger.merge(local: local, remote: remote, sessionKey: key) else {
            struct Declined: Error {}
            throw Declined()
        }
        return result
    }

    private func liveEntries(_ merged: KDBXMerger.Merged) throws -> [KPEntry] {
        let binID = try XCTUnwrap(merged.meta.recycleBinUUID, "The merge created a bin the old copy lacks")
        return merged.rootGroup.allEntriesExcludingRecycleBin(binID)
    }
}

private extension KPGroup {
    func group(_ groupID: UUID) -> KPGroup? {
        id == groupID ? self : groups.lazy.compactMap { $0.group(groupID) }.first
    }

    func allEntriesExcludingRecycleBin(_ binID: UUID) -> [KPEntry] {
        id == binID ? [] : entries + groups.flatMap { $0.allEntriesExcludingRecycleBin(binID) }
    }
}
