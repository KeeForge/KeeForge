import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class DatabaseCommandsTests: XCTestCase {
    func testGroupDeleteConfirmationNamesOnlyTheContentsTheGroupHas() {
        func message(entries: Int, groups: Int, recycles: Bool = true) -> String {
            PendingDeletion.group(PendingGroupDeletion(
                groupID: UUID(), groupName: "Work", entryCount: entries,
                nestedGroupCount: groups, sendToRecycleBin: recycles
            )).confirmationMessage
        }
        XCTAssertEqual(message(entries: 3, groups: 1),
                       "\"Work\" contains 3 entries and 1 nested group. The group and its contents will be moved to the Recycle Bin.")
        XCTAssertEqual(message(entries: 1, groups: 0),
                       "\"Work\" contains 1 entry. The group and its contents will be moved to the Recycle Bin.")
        XCTAssertEqual(message(entries: 0, groups: 2),
                       "\"Work\" contains 2 nested groups. The group and its contents will be moved to the Recycle Bin.")
        XCTAssertEqual(message(entries: 0, groups: 0), "\"Work\" is empty. The group will be moved to the Recycle Bin.")
        XCTAssertEqual(message(entries: 0, groups: 0, recycles: false),
                       "\"Work\" is empty. The group will be removed immediately and cannot be restored from KeeForge.")
    }

    func testEnablementWithoutSessionAndWhileLocked() throws {
        assertEnablement(DatabaseCommands(session: nil), unlocked: false, writable: false, hasSession: false)
        let session = try makeSession()
        assertEnablement(DatabaseCommands(session: session), unlocked: false, writable: false)
        let commands = DatabaseCommands(session: session)
        commands.newEntry()
        commands.newGroup()
        commands.editEntry()
        commands.deleteSelection()
        assertRequests(session, expected: 0)
        XCTAssertFalse(commands.deletesPermanently)
    }

    func testUnlockedWritableAndReadOnlyEnablementAndRequests() async throws {
        for readOnly in [false, true] {
            let session = try makeSession(readOnly: readOnly)
            await session.unlock(password: "testpassword123")
            defer { session.lockRequest(force: true) }
            XCTAssertEqual(session.state, .unlocked)
            session.workspace.selectedEntryID = nil
            session.workspace.selectedGroupID = nil
            let commands = DatabaseCommands(session: session)
            assertEnablement(commands, unlocked: true, writable: !readOnly)
            commands.newEntry()
            commands.newGroup()
            commands.editEntry()
            commands.deleteSelection()
            XCTAssertEqual(session.workspace.newEntryRequestID, readOnly ? 0 : 1)
            XCTAssertEqual(session.workspace.newGroupRequestID, readOnly ? 0 : 1)
            XCTAssertEqual(session.workspace.editEntryRequestID, 0)
            XCTAssertEqual(session.workspace.deleteSelectionRequestID, 0)

            session.workspace.selectedEntryID = try XCTUnwrap(session.rootGroup?.allEntries.first).id
            XCTAssertEqual(commands.canEditEntry, !readOnly)
            XCTAssertEqual(commands.canDelete, !readOnly)
            commands.editEntry()
            commands.deleteSelection()
            XCTAssertEqual(session.workspace.editEntryRequestID, readOnly ? 0 : 1)
            XCTAssertEqual(session.workspace.deleteSelectionRequestID, readOnly ? 0 : 1)
        }
    }

    func testAnOpenInlineEditorFreezesCreationEditDeleteAndFindAndTargetsTheEditedEntry() async throws {
        let key = SymmetricKey(size: .bits256)
        let selected = KPEntry(title: "Selected", username: "selected-user")
        let edited = KPEntry(title: "Edited", password: try EncryptedValue.encrypt("edited-secret", using: key))
        let session = try makeSession(root: KPGroup(name: "Root", entries: [selected, edited]), key: key)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        session.workspace.selectedEntryID = selected.id

        let closed = DatabaseCommands(session: session)
        XCTAssertEqual(closed.commandEntryID, selected.id)
        XCTAssertTrue(closed.canCopyUsername)
        XCTAssertFalse(closed.canCopyPassword)
        XCTAssertFalse(closed.canShowPasswordInLargeType)
        XCTAssertTrue(closed.canNewEntry)
        XCTAssertTrue(closed.canEditEntry)
        XCTAssertTrue(closed.canFind)

        for editor in [DatabaseCommands.OpenEditor.entry(edited.id), .newEntry] {
            let commands = DatabaseCommands(session: session, openEditor: editor)
            XCTAssertFalse(commands.canNewEntry)
            XCTAssertFalse(commands.canNewGroup)
            XCTAssertFalse(commands.canEditEntry)
            XCTAssertFalse(commands.canDelete)
            XCTAssertFalse(commands.canFind)
            XCTAssertTrue(commands.canLock, "Lock asks the editor first")
            XCTAssertTrue(commands.canCloseDatabase)
            commands.newEntry()
            commands.newGroup()
            commands.editEntry()
            commands.deleteSelection()
            XCTAssertEqual(session.workspace.newEntryRequestID, 0)
            XCTAssertEqual(session.workspace.newGroupRequestID, 0)
            XCTAssertEqual(session.workspace.editEntryRequestID, 0)
            XCTAssertEqual(session.workspace.deleteSelectionRequestID, 0)
        }

        let editing = DatabaseCommands(session: session, openEditor: .entry(edited.id))
        XCTAssertEqual(editing.commandEntryID, edited.id)
        XCTAssertFalse(editing.canCopyUsername)
        XCTAssertTrue(editing.canCopyPassword, "Copies act on the edited entry")
        XCTAssertTrue(editing.canShowPasswordInLargeType)
        let creating = DatabaseCommands(session: session, openEditor: .newEntry)
        XCTAssertNil(creating.commandEntryID, "A new entry has nothing stored to copy")
        XCTAssertFalse(creating.canCopyPassword)
        XCTAssertFalse(creating.canCopyUsername)
        XCTAssertFalse(creating.canShowPasswordInLargeType)
        XCTAssertNil(DatabaseCommands(session: nil, openEditor: .entry(edited.id)).commandEntryID)
    }

    func testCopyEnablementFollowsFieldsAndBulkSelectionEvenWhenReadOnly() async throws {
        let key = SymmetricKey(size: .bits256)
        let entries = [
            KPEntry(title: "Empty"),
            KPEntry(title: "Username", username: "user"),
            KPEntry(title: "Password", password: try EncryptedValue.encrypt("secret", using: key)),
            KPEntry(title: "URL", url: "https://example.com"),
            KPEntry(title: "Code", totpConfig: TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key))),
        ]
        let root = KPGroup(name: "Root", entries: entries)
        for readOnly in [false, true] {
            let session = try makeSession(readOnly: readOnly, root: root, key: key)
            await session.unlock(password: "testpassword123")
            try await session.reloadDiscardingDraft()
            defer { session.lockRequest(force: true) }
            let action = EntrySecretAction()
            let commands = DatabaseCommands(session: session, passwordCopyAction: action)
            for (index, entry) in entries.enumerated() {
                session.workspace.selectedEntryID = entry.id
                XCTAssertEqual(commands.canCopyUsername, index == 1)
                XCTAssertEqual(commands.canCopyPassword, index == 2)
                XCTAssertEqual(commands.canCopyURL, index == 3)
                XCTAssertEqual(commands.canCopyVerificationCode, index == 4)
                XCTAssertEqual(commands.canShowPasswordInLargeType, index == 2, "Large Type needs only a password")
            }
            session.workspace.selectedEntryID = entries[2].id
            let task = try XCTUnwrap(action.perform(authenticate: {}, isCurrent: { true }, disclose: {}))
            XCTAssertFalse(commands.canCopyPassword)
            XCTAssertFalse(commands.canShowPasswordInLargeType)
            await task.value
            XCTAssertTrue(commands.canCopyPassword)
            session.workspace.beginEntrySelection(with: entries[2].id)
            XCTAssertFalse(commands.canCopyUsername)
            XCTAssertFalse(commands.canCopyPassword)
            XCTAssertFalse(commands.canShowPasswordInLargeType)
            XCTAssertFalse(commands.canCopyURL)
            XCTAssertFalse(commands.canCopyVerificationCode)
            XCTAssertFalse(commands.canEditEntry)
            XCTAssertEqual(commands.canDelete, readOnly == false, "Delete takes the picks unless read-only")
        }
    }

    func testEntryRowMenuCopiesTheVerificationCodeAndGatesChangeIcon() async throws {
        let key = SymmetricKey(size: .bits256)
        let config = TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key))
        let code = KPEntry(title: "Code", totpConfig: config)
        let plain = KPEntry(title: "Plain")
        let session = try makeSession(root: KPGroup(name: "Root", entries: [code, plain]), key: key)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }

        let row = EntryRowActions(entryID: code.id, session: session)
        XCTAssertTrue(row.canCopyVerificationCode)
        XCTAssertTrue(row.canChangeIcon)
        XCTAssertFalse(EntryRowActions(entryID: plain.id, session: session).canCopyVerificationCode)

        var copied: [String] = []
        let before = TOTPGenerator.generateCode(config: config, sessionKey: try XCTUnwrap(session.sessionKey))
        row.copyVerificationCode { copied.append($0) }
        let after = TOTPGenerator.generateCode(config: config, sessionKey: try XCTUnwrap(session.sessionKey))
        EntryRowActions(entryID: plain.id, session: session).copyVerificationCode { copied.append($0) }
        XCTAssertEqual(copied.count, 1)
        XCTAssertTrue([before, after].contains(copied[0]))

        try session.deleteEntry(code.id, sendToRecycleBin: true)
        XCTAssertFalse(EntryRowActions(entryID: code.id, session: session).canChangeIcon, "A recycled entry is not edited in place")

        session.lockRequest(force: true)
        let locked = EntryRowActions(entryID: code.id, session: session)
        XCTAssertFalse(locked.canCopyVerificationCode)
        locked.copyVerificationCode { copied.append($0) }
        XCTAssertEqual(copied.count, 1)

        let readOnly = try makeSession(readOnly: true, root: KPGroup(name: "Root", entries: [code]), key: key)
        await readOnly.unlock(password: "testpassword123")
        try await readOnly.reloadDiscardingDraft()
        defer { readOnly.lockRequest(force: true) }
        let frozen = EntryRowActions(entryID: code.id, session: readOnly)
        XCTAssertFalse(frozen.canChangeIcon)
        XCTAssertTrue(frozen.canCopyVerificationCode, "Copying a code is not an edit")
    }

    func testPerEntryCopyActsOnTheNamedEntryWithoutAPromptOnlyWhileUnlocked() async throws {
        let key = SymmetricKey(size: .bits256)
        let config = TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key))
        let source = KPEntry(title: "Source", username: "alice")
        let target = KPEntry(
            title: "Target",
            username: "{REF:U@T:Source}",
            password: try EncryptedValue.encrypt("secret", using: key),
            url: "https://example.com",
            totpConfig: config
        )
        let session = try makeSession(root: KPGroup(name: "Root", entries: [source, target]), key: key)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        // The named entry is neither selected nor the command entry.
        session.workspace.selectedEntryID = source.id
        session.workspace.beginEntrySelection(with: source.id)
        let commands = DatabaseCommands(session: session)

        XCTAssertTrue(commands.canCopyUsername(entryID: target.id))
        XCTAssertTrue(commands.canCopyPassword(entryID: target.id))
        XCTAssertTrue(commands.canCopyURL(entryID: target.id))
        XCTAssertTrue(commands.canCopyVerificationCode(entryID: target.id))
        XCTAssertFalse(commands.canCopyPassword(entryID: source.id))
        XCTAssertFalse(commands.canCopyURL(entryID: source.id))
        XCTAssertFalse(commands.canCopyVerificationCode(entryID: source.id))
        XCTAssertFalse(commands.canCopyUsername(entryID: UUID()))

        var copied: [String] = []
        commands.copyUsername(entryID: target.id, currentSession: { session }, copy: { copied.append($0) })
        commands.copyURL(entryID: target.id, currentSession: { session }, copy: { copied.append($0) })
        let before = TOTPGenerator.generateCode(config: config, sessionKey: try XCTUnwrap(session.sessionKey))
        commands.copyVerificationCode(entryID: target.id) { copied.append($0) }
        let after = TOTPGenerator.generateCode(config: config, sessionKey: try XCTUnwrap(session.sessionKey))
        commands.copyUsername(entryID: UUID(), currentSession: { session }, copy: { copied.append($0) })
        XCTAssertEqual(Array(copied.prefix(2)), ["alice", "https://example.com"])
        XCTAssertEqual(copied.count, 3)
        XCTAssertTrue([before, after].contains(copied[2]))

        session.lockRequest(force: true)
        let locked = DatabaseCommands(session: session)
        XCTAssertFalse(locked.canCopyUsername(entryID: target.id))
        XCTAssertFalse(locked.canCopyPassword(entryID: target.id))
        XCTAssertFalse(locked.canCopyURL(entryID: target.id))
        XCTAssertFalse(locked.canCopyVerificationCode(entryID: target.id))
        locked.copyUsername(entryID: target.id, currentSession: { session }, copy: { copied.append($0) })
        locked.copyURL(entryID: target.id, currentSession: { session }, copy: { copied.append($0) })
        locked.copyVerificationCode(entryID: target.id) { copied.append($0) }
        locked.copyPassword(entryID: target.id, currentSession: { session })
        XCTAssertEqual(copied.count, 3)
        XCTAssertFalse(locked.passwordCopyAction.isAuthenticating)
    }

    func testAUsernameOrURLReachingAPasswordCopiesOnlyThroughTheGate() async throws {
        let key = SymmetricKey(size: .bits256)
        let source = KPEntry(title: "Source", username: "plain", password: try EncryptedValue.encrypt("hunter2", using: key))
        let alias = KPEntry(title: "Alias", username: "{REF:P@I:\(source.id.kdbxHexString)}",
                            url: "https://example.com/{REF:P@T:Source}")
        let session = try makeSession(root: KPGroup(name: "Root", entries: [source, alias]), key: key)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        let action = EntrySecretAction()
        let commands = DatabaseCommands(session: session, passwordCopyAction: action)
        var copied: [String] = []

        XCTAssertNil(commands.copyUsername(entryID: source.id, currentSession: { session }, copy: { copied.append($0) }),
                     "A plain username copies at once")
        XCTAssertEqual(copied, ["plain"])

        let username = try XCTUnwrap(commands.copyUsername(entryID: alias.id, currentSession: { session },
                                                           authenticate: {}, copy: { copied.append($0) }))
        XCTAssertEqual(copied, ["plain"], "Nothing before authentication")
        await username.value
        let url = try XCTUnwrap(commands.copyURL(entryID: alias.id, currentSession: { session },
                                                 authenticate: {}, copy: { copied.append($0) }))
        await url.value
        XCTAssertEqual(copied, ["plain", "hunter2", "https://example.com/hunter2"])

        let declined = try XCTUnwrap(commands.copyUsername(entryID: alias.id, currentSession: { session },
                                                           authenticate: { throw CancellationError() },
                                                           copy: { copied.append($0) }))
        await declined.value
        XCTAssertNil(commands.copyUsername(entryID: alias.id, currentSession: { nil }, authenticate: {},
                                           copy: { copied.append($0) }), "A window that lost its session starts no prompt")
        XCTAssertEqual(copied.count, 3, "A declined prompt or a window that lost its session copies nothing")
    }

    func testProtectedStandardFieldsCopyOnlyThroughTheGateAndNeverShowOrMatchUngated() async throws {
        let harness = SecretAccessGateHarness(gracePeriod: .alwaysAsk)
        let key = SymmetricKey(size: .bits256)
        let entry = KPEntry(title: "Hidden", username: "alice", url: "https://secret.example", notes: "vault note",
                            protectedStringKeys: ["Title", "UserName", "URL", "Notes"])
        let plain = KPEntry(title: "Plain", username: "bob", url: "https://plain.example", notes: "open note")
        let session = try makeSession(root: KPGroup(name: "Root", entries: [entry, plain]), key: key,
                                      secretAccess: harness.gate)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        let action = EntrySecretAction()
        let commands = DatabaseCommands(session: session, passwordCopyAction: action)
        var copied: [String] = []

        XCTAssertEqual(session.resolvingFieldReferences(of: .username, in: entry), PasswordVisualStyle.concealedText)
        XCTAssertEqual(session.resolvingFieldReferences(of: .username, in: plain), "bob")
        XCTAssertEqual(session.fieldReferenceResolution(of: .url, in: entry), .needsProtectedValue)
        session.searchesProtectedFields = false
        XCTAssertEqual(session.entries(matching: "alice").map(\.id), [], "Switched off, a protected username is not searched")
        XCTAssertEqual(session.entries(matching: "secret.example").map(\.id), [])
        XCTAssertEqual(session.entries(matching: "vault note").map(\.id), [])
        XCTAssertEqual(session.entries(matching: "Hidden").map(\.id), [entry.id], "The title still matches")
        XCTAssertEqual(session.entries(matching: "bob").map(\.id), [plain.id])

        harness.promptSucceeds = false
        await commands.copyUsername(entryID: entry.id, currentSession: { session }, copy: { copied.append($0) })?.value
        await commands.copyURL(entryID: entry.id, currentSession: { session }, copy: { copied.append($0) })?.value
        let declinedRowCopy = try XCTUnwrap(
            EntryRowActions(entryID: entry.id, session: session).copyUsername(using: action) { copied.append($0) }
        )
        await declinedRowCopy.value
        XCTAssertEqual(copied, [], "A declined prompt copies nothing")
        XCTAssertEqual(harness.promptReasons, Array(repeating: String(localized: "Copy protected field"), count: 3))

        harness.promptSucceeds = true
        await commands.copyUsername(entryID: entry.id, currentSession: { session }, copy: { copied.append($0) })?.value
        await commands.copyURL(entryID: entry.id, currentSession: { session }, copy: { copied.append($0) })?.value
        let approvedRowCopy = try XCTUnwrap(
            EntryRowActions(entryID: entry.id, session: session).copyUsername(using: action) { copied.append($0) }
        )
        await approvedRowCopy.value
        XCTAssertNil(commands.copyUsername(entryID: plain.id, currentSession: { session }, copy: { copied.append($0) }),
                     "An unprotected username copies at once")
        XCTAssertEqual(copied, ["alice", "https://secret.example", "alice", "bob"])
        XCTAssertEqual(harness.promptReasons.count, 6)
    }

    func testTheSharedRowActionGatesAUsernameReachingAPassword() async throws {
        let harness = SecretAccessGateHarness(gracePeriod: .alwaysAsk)
        let key = SymmetricKey(size: .bits256)
        let source = KPEntry(title: "Source", username: "plain", password: try EncryptedValue.encrypt("hunter2", using: key))
        let alias = KPEntry(title: "Alias", username: "{REF:P@I:\(source.id.kdbxHexString)}")
        let session = try makeSession(root: KPGroup(name: "Root", entries: [source, alias]), key: key,
                                      secretAccess: harness.gate)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        let action = EntrySecretAction()
        var copied: [String] = []

        XCTAssertNil(EntryRowActions(entryID: source.id, session: session).copyUsername(using: action) { copied.append($0) })
        XCTAssertEqual(copied, ["plain"])
        XCTAssertTrue(harness.promptReasons.isEmpty, "A plain username needs no prompt")

        harness.promptSucceeds = false
        let declined = try XCTUnwrap(
            EntryRowActions(entryID: alias.id, session: session).copyUsername(using: action) { copied.append($0) }
        )
        await declined.value
        XCTAssertEqual(harness.promptReasons, [String(localized: "Copy protected field")])
        XCTAssertEqual(copied, ["plain"], "A declined prompt copies nothing")

        harness.promptSucceeds = true
        harness.duringPrompt = { session.lockRequest(force: true) }
        let lockedDuringPrompt = try XCTUnwrap(
            EntryRowActions(entryID: alias.id, session: session).copyUsername(using: action) { copied.append($0) }
        )
        await lockedDuringPrompt.value
        XCTAssertEqual(copied, ["plain"], "A lock during the prompt discloses nothing")

        harness.duringPrompt = nil
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        let approved = try XCTUnwrap(
            EntryRowActions(entryID: alias.id, session: session).copyUsername(using: action) { copied.append($0) }
        )
        await approved.value
        XCTAssertEqual(copied, ["plain", "hunter2"])
    }

    func testLargeTypePresentsThePasswordOnlyAfterTheGateAndItsRechecks() async throws {
        let harness = SecretAccessGateHarness(gracePeriod: .alwaysAsk)
        let key = SymmetricKey(size: .bits256)
        let entry = KPEntry(title: "Entry", password: try EncryptedValue.encrypt("hunter2", using: key))
        let other = KPEntry(title: "Other", username: "plain")
        let session = try makeSession(root: KPGroup(name: "Root", entries: [entry, other]), key: key,
                                      secretAccess: harness.gate)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        let action = EntrySecretAction()
        let commands = DatabaseCommands(session: session, passwordCopyAction: action)
        session.workspace.selectedEntryID = entry.id
        XCTAssertTrue(commands.canShowPasswordInLargeType)
        XCTAssertFalse(commands.canShowPasswordInLargeType(entryID: other.id))
        var presented: [String] = []

        XCTAssertNil(commands.showPasswordInLargeType(entryID: other.id, currentSession: { session }) {
            presented.append($0)
        }, "No password, no prompt")
        harness.promptSucceeds = false
        await commands.showPasswordInLargeType(entryID: entry.id, currentSession: { session }) {
            presented.append($0)
        }?.value
        XCTAssertEqual(harness.promptReasons, [String(localized: "View password")])
        XCTAssertTrue(presented.isEmpty, "A declined prompt shows nothing")

        harness.promptSucceeds = true
        harness.duringPrompt = { session.workspace.selectedEntryID = other.id }
        await commands.showPasswordInLargeType(entryID: entry.id, currentSession: { session }) {
            presented.append($0)
        }?.value
        XCTAssertTrue(presented.isEmpty, "A selection change during the prompt shows nothing")

        session.workspace.selectedEntryID = entry.id
        harness.duringPrompt = nil
        XCTAssertNil(commands.showPasswordInLargeType(entryID: entry.id, currentSession: { nil }) {
            presented.append($0)
        }, "A window that lost its session starts no prompt")
        let pending = try XCTUnwrap(commands.showPasswordInLargeType(entryID: entry.id, currentSession: { session }) {
            presented.append($0)
        })
        XCTAssertFalse(commands.canShowPasswordInLargeType, "One prompt at a time")
        await pending.value
        XCTAssertEqual(presented, ["hunter2"])

        session.lockRequest(force: true)
        XCTAssertFalse(commands.canShowPasswordInLargeType(entryID: entry.id))
        XCTAssertNil(commands.showPasswordInLargeType(entryID: entry.id, currentSession: { session }) {
            presented.append($0)
        })
    }

    func testCopyEntryValueGatesProtectedAndReferenceProtectedValuesOfAnyField() async throws {
        let key = SymmetricKey(size: .bits256)
        let source = KPEntry(title: "Source", password: try EncryptedValue.encrypt("hunter2", using: key))
        let entry = KPEntry(
            title: "Entry",
            customFields: ["Host": "db.local", "Token": "s3cret", "Alias": "{REF:P@T:Source}"],
            protectedStringKeys: ["Token"]
        )
        let session = try makeSession(root: KPGroup(name: "Root", entries: [source, entry]), key: key)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        let action = EntrySecretAction()
        var copied: [String] = []
        func copy(_ key: String, isProtected: Bool, authenticate: @escaping @MainActor () async throws -> Void)
            -> Task<Void, Never>? {
            DatabaseCommands.copyEntryValue(entryID: entry.id, in: session, action: action, isProtected: isProtected,
                                            raw: { $0.customFields[key] }, currentSession: { session },
                                            authenticate: authenticate, copy: { copied.append($0) })
        }

        XCTAssertNil(copy("Host", isProtected: false, authenticate: { XCTFail("No prompt for a plain value") }))
        XCTAssertNil(copy("Missing", isProtected: false, authenticate: {}), "A missing value copies nothing")
        XCTAssertEqual(copied, ["db.local"])

        await copy("Token", isProtected: true, authenticate: { throw CancellationError() })?.value
        await copy("Alias", isProtected: false, authenticate: { throw CancellationError() })?.value
        XCTAssertEqual(copied, ["db.local"], "Declined prompts copy nothing")

        await copy("Token", isProtected: true, authenticate: {})?.value
        await copy("Alias", isProtected: false, authenticate: {})?.value
        XCTAssertEqual(copied, ["db.local", "s3cret", "hunter2"])
    }

    func testDeleteVariantForActiveAndRecycledEntriesAndGroups() async throws {
        let activeEntry = KPEntry(title: "Active")
        let recycledEntry = KPEntry(title: "Recycled")
        let activeGroup = KPGroup(name: "Active", entries: [activeEntry])
        let recycledGroup = KPGroup(name: "Recycled", entries: [recycledEntry])
        let bin = KPGroup(name: "Recycle Bin", groups: [recycledGroup])
        let root = KPGroup(name: "Root", groups: [activeGroup, bin], recycleBinUUID: bin.id)
        let session = try makeSession(root: root)
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        let commands = DatabaseCommands(session: session)
        for (group, entry, permanent) in [(activeGroup, activeEntry, false), (recycledGroup, recycledEntry, true)] {
            session.workspace.selectedGroupID = group.id
            XCTAssertTrue(commands.canDelete)
            XCTAssertEqual(commands.deletesPermanently, permanent)
            session.workspace.selectedEntryID = entry.id
            XCTAssertTrue(commands.canDelete)
            XCTAssertEqual(commands.deletesPermanently, permanent)
            let revision = session.contentRevision
            commands.deleteSelection()
            XCTAssertNotNil(session.entry(withID: entry.id), "Delete must request confirmation before mutation")
            XCTAssertEqual(session.contentRevision, revision)
        }
        XCTAssertEqual(session.workspace.deleteSelectionRequestID, 2)

        session.workspace.selectedGroupID = activeGroup.id
        session.workspace.setEntrySelection([activeEntry.id, recycledEntry.id])
        XCTAssertTrue(commands.canDelete)
        XCTAssertFalse(commands.deletesPermanently, "Several picks are recycled: the menu reads Delete")
        XCTAssertEqual(session.deletableSelection, .entries([activeEntry.id]))
        commands.deleteSelection()
        XCTAssertEqual(session.workspace.deleteSelectionRequestID, 3)
        XCTAssertFalse(session.isEntryInRecycleBin(entryID: activeEntry.id), "Only the confirmation deletes")
    }

    func testACollectionSelectionKeepsCreationAndOffersOnlyEntryDeletion() async throws {
        let entry = KPEntry(title: "Listed")
        let group = KPGroup(name: "Work", entries: [entry])
        let session = try makeSession(root: KPGroup(name: "Root", groups: [group]))
        await session.unlock(password: "testpassword123")
        try await session.reloadDiscardingDraft()
        defer { session.lockRequest(force: true) }
        let commands = DatabaseCommands(session: session)
        session.workspace.selectedCollection = .allEntries
        XCTAssertTrue(commands.canNewEntry)
        XCTAssertTrue(commands.canNewGroup)
        XCTAssertFalse(commands.canDelete, "A collection is not a group to delete")
        XCTAssertNil(session.deletableSelection)

        session.workspace.selectedEntryID = entry.id
        XCTAssertTrue(commands.canEditEntry)
        XCTAssertTrue(commands.canDelete)
        XCTAssertEqual(session.deletableSelection, .entry(entry.id))
    }

    func testManualLockLocksAndClearsCommandAvailability() async throws {
        let session = try makeSession()
        await session.unlock(password: "testpassword123")
        let commands = DatabaseCommands(session: session)
        commands.lock()
        XCTAssertEqual(session.state, .locked)
        XCTAssertTrue(session.didManuallyLock)
        XCTAssertNil(session.sessionKey)
        assertEnablement(commands, unlocked: false, writable: false)
    }

    func testSaveRequiresDirtyWritableIdleSessionAndHandlesFailure() async throws {
        let gate = SaveGate()
        let session = try makeSession(save: { _, _, _, _, _, _, _ in
            await gate.suspend()
            throw CocoaError(.fileWriteNoPermission)
        })
        await session.unlock(password: "testpassword123")
        defer { session.lockRequest(force: true) }
        let commands = DatabaseCommands(session: session)
        XCTAssertFalse(commands.canSave)
        try session.applyEntryEdit(.createEntry(
            parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: try XCTUnwrap(session.rootGroup)),
            draft: EntryDraftPayload(title: "Unsaved", password: "secret")
        ))
        XCTAssertTrue(commands.canSave)
        let readOnly = try makeSession(readOnly: true)
        await readOnly.unlock(password: "testpassword123")
        defer { readOnly.lockRequest(force: true) }
        readOnly.draft = try DatabaseDraft(
            rootGroup: XCTUnwrap(readOnly.rootGroup), meta: KPMeta(), sessionKey: XCTUnwrap(readOnly.sessionKey)
        ).apply(.createEntry(
            parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: try XCTUnwrap(readOnly.rootGroup)),
            draft: EntryDraftPayload(title: "Retained draft", password: "secret")
        ))
        XCTAssertTrue(readOnly.isDirty)
        XCTAssertFalse(DatabaseCommands(session: readOnly).canSave)
        let task = try XCTUnwrap(commands.save())
        await gate.waitUntilStarted()
        XCTAssertTrue(session.isSaving)
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(commands.canSave)
        await gate.release()
        await task.value
        XCTAssertNotNil(session.saveError)
        XCTAssertTrue(commands.canSave)
    }

    private func assertEnablement(
        _ commands: DatabaseCommands, unlocked: Bool, writable: Bool, hasSession: Bool = true,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(commands.canNewEntry, writable, file: file, line: line)
        XCTAssertEqual(commands.canNewGroup, writable, file: file, line: line)
        XCTAssertFalse(commands.canSave, file: file, line: line)
        XCTAssertEqual(commands.canCloseDatabase, hasSession, file: file, line: line)
        XCTAssertFalse(commands.canCopyUsername, file: file, line: line)
        XCTAssertFalse(commands.canCopyPassword, file: file, line: line)
        XCTAssertFalse(commands.canCopyURL, file: file, line: line)
        XCTAssertFalse(commands.canCopyVerificationCode, file: file, line: line)
        XCTAssertFalse(commands.canShowPasswordInLargeType, file: file, line: line)
        XCTAssertFalse(commands.canEditEntry, file: file, line: line)
        XCTAssertFalse(commands.canDelete, file: file, line: line)
        XCTAssertEqual(commands.canFind, unlocked, file: file, line: line)
        XCTAssertEqual(commands.canLock, unlocked, file: file, line: line)
    }

    private func assertRequests(_ session: DatabaseViewModel, expected: Int) {
        XCTAssertEqual(session.workspace.newEntryRequestID, expected)
        XCTAssertEqual(session.workspace.newGroupRequestID, expected)
        XCTAssertEqual(session.workspace.editEntryRequestID, expected)
        XCTAssertEqual(session.workspace.deleteSelectionRequestID, expected)
    }

    private func makeSession(
        readOnly: Bool = false,
        root: KPGroup = KPGroup(name: "Root"),
        key: SymmetricKey = SymmetricKey(size: .bits256),
        secretAccess: SecretAccessGate = SecretAccessGate(),
        save: @escaping DatabaseViewModel.LocalSaveOperation = { _, _, _, hash, _, _, _ in .saved(newSHA512: hash) }
    ) throws -> DatabaseViewModel {
        let url = try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self))
        var reference = try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: false)
        reference.isReadOnly = readOnly
        return DatabaseViewModel(
            databaseReference: reference,
            localSaveOperation: save,
            reloadOperation: { reference, _ in
                DatabaseViewModel.ReloadedDatabase(
                    reference: reference, rootGroup: root,
                    meta: KPMeta(recycleBin: root.recycleBinUUID.map { .group($0) }),
                    formatVersion: .kdbx4(minor: 1), sessionKey: key,
                    openTimeSHA512: Data("command-tree".utf8), binaryPool: BinaryPool(rawFields: [])
                )
            },
            localReadKeyPersistOperation: { _, _, _ in false },
            storedKeyPresenceCheck: { _ in false },
            secretAccess: secretAccess
        )
    }

    private actor SaveGate {
        private var completion: CheckedContinuation<Void, Never>?
        private var started: CheckedContinuation<Void, Never>?

        func suspend() async {
            await withCheckedContinuation {
                completion = $0
                started?.resume()
                started = nil
            }
        }

        func waitUntilStarted() async {
            guard completion == nil else { return }
            await withCheckedContinuation { started = $0 }
        }

        func release() {
            completion?.resume()
            completion = nil
        }
    }
}
