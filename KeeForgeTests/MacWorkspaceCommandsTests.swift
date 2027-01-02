#if os(macOS)
import CryptoKit
import XCTest
@testable import KeeForge

@MainActor
final class MacWorkspaceCommandsTests: XCTestCase {
    private static let sortDefaultsKeys = ["KeeForge.sortOrder", "KeeForge.sortAscending"]
    private var savedSortDefaults: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        savedSortDefaults = Self.sortDefaultsKeys.reduce(into: [:]) { $0[$1] = UserDefaults.standard.object(forKey: $1) }
    }

    override func tearDown() async throws {
        for key in Self.sortDefaultsKeys {
            UserDefaults.standard.set(savedSortDefaults[key], forKey: key)
        }
        try await super.tearDown()
    }

    /// Root ▸ Work (two entries, a Servers subgroup), Root ▸ Empty, and a
    /// Recycle Bin holding Gone and an Old subgroup.
    private struct Tree {
        let first: KPEntry
        let second: KPEntry
        let gone: KPEntry
        let work: KPGroup
        let servers: KPGroup
        let empty: KPGroup
        let recycleBin: KPGroup
        let root: KPGroup

        init(key: SymmetricKey) throws {
            first = KPEntry(title: "First", username: "one", password: try EncryptedValue.encrypt("1", using: key))
            second = KPEntry(title: "Second", username: "two", password: try EncryptedValue.encrypt("2", using: key))
            gone = KPEntry(title: "Gone", username: "old", password: try EncryptedValue.encrypt("3", using: key))
            servers = KPGroup(name: "Servers")
            work = KPGroup(name: "Work", entries: [first, second], groups: [servers])
            empty = KPGroup(name: "Empty")
            recycleBin = KPGroup(name: "Recycle Bin", entries: [gone], groups: [KPGroup(name: "Old", groups: [KPGroup(name: "Older")])])
            root = KPGroup(name: "Root", groups: [work, empty, recycleBin], recycleBinUUID: recycleBin.id)
        }
    }

    func testOpeningTheEntrysOwnGroupEndsTheSearchAndKeepsTheEntrySelected() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        session.workspace.selectedGroupID = tree.empty.id
        session.searchText = "First"
        session.workspace.selectedEntryID = tree.first.id

        commands.openGroup(tree.work.id, fromEntryID: tree.first.id)

        XCTAssertEqual(session.searchText, "")
        XCTAssertEqual(session.workspace.selectedGroupID, tree.work.id)
        XCTAssertEqual(session.workspace.selectedEntryID, tree.first.id)

        session.workspace.selectedCollection = .allEntries
        session.workspace.setEntrySelection([tree.first.id, tree.second.id])
        commands.openParentGroup(ofEntryID: tree.second.id)
        XCTAssertNil(session.workspace.selectedCollection)
        XCTAssertNil(session.workspace.entrySelection)
        XCTAssertEqual(session.workspace.selectedGroupID, tree.work.id)
        XCTAssertEqual(session.workspace.selectedEntryID, tree.second.id)
    }

    func testOpeningAGroupThatDoesNotListTheEntryClearsTheEntry() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        // The sidebar still has the group from before the search.
        session.workspace.selectedGroupID = tree.empty.id
        session.searchText = "First"
        session.workspace.selectedEntryID = tree.first.id

        commands.openGroup(tree.empty.id, fromEntryID: tree.first.id)

        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .group(tree.empty.id))
        XCTAssertNil(session.workspace.selectedEntryID)
    }

    func testOpenGroupDoesNothingForAMissingGroupAnOpenEditorOrALockedSession() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        session.workspace.selectedGroupID = tree.empty.id
        session.searchText = "First"
        session.workspace.selectedEntryID = tree.first.id
        func assertUnchanged(_ message: String) {
            XCTAssertEqual(session.searchText, "First", message)
            XCTAssertEqual(session.workspace.selectedGroupID, tree.empty.id, message)
            XCTAssertEqual(session.workspace.selectedEntryID, tree.first.id, message)
        }

        commands.openGroup(UUID(), fromEntryID: tree.first.id)
        commands.openParentGroup(ofEntryID: UUID())
        assertUnchanged("missing")

        presentation.beginEntryEdit(entryID: tree.first.id, in: session)
        XCTAssertNotNil(presentation.entryEditor)
        commands.openParentGroup(ofEntryID: tree.first.id)
        assertUnchanged("editor")
        presentation.closeEntryEditor()

        session.lockRequest(force: true)
        commands.openGroup(tree.work.id, fromEntryID: tree.first.id)
        commands.openParentGroup(ofEntryID: tree.first.id)
        XCTAssertNil(session.workspace.selectedGroupID)
        XCTAssertNil(session.workspace.selectedEntryID)
    }

    func testNoTargetOrALockedSessionDisablesEveryCommand() async throws {
        let (session, presentation, _) = try await makeSession()
        assertDisabled(MacWorkspaceCommands(session: nil, presentation: presentation))
        XCTAssertTrue(MacWorkspaceCommands(session: session, presentation: presentation).canShowCollection)

        session.lockRequest(force: true)
        assertDisabled(MacWorkspaceCommands(session: session, presentation: presentation))
        MacWorkspaceCommands(session: session, presentation: presentation).showDatabaseSettings()
        MacWorkspaceCommands(session: session, presentation: presentation).changeMasterKey()
        XCTAssertFalse(presentation.isShowingDatabaseDetails)
        XCTAssertFalse(presentation.masterKeyChangeRequested)
    }

    func testChangeMasterKeyOpensSettingsWithTheRequestAndIsDimmedReadOnly() async throws {
        let (session, presentation, _) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertTrue(commands.canChangeMasterKey)
        commands.changeMasterKey()
        XCTAssertTrue(presentation.isShowingDatabaseDetails)
        XCTAssertTrue(presentation.masterKeyChangeRequested)
        presentation.reset()
        XCTAssertFalse(presentation.masterKeyChangeRequested)

        let (readOnly, other, _) = try await makeSession(readOnly: true)
        let dimmed = MacWorkspaceCommands(session: readOnly, presentation: other)
        XCTAssertTrue(dimmed.canShowDatabaseSettings)
        XCTAssertFalse(dimmed.canChangeMasterKey)
        dimmed.changeMasterKey()
        XCTAssertFalse(other.isShowingDatabaseDetails)
        XCTAssertFalse(other.masterKeyChangeRequested)
    }

    func testLibraryCommandsSelectTheCollectionAsTheSidebarDoes() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertFalse(commands.isShowing(.allEntries))

        commands.show(.verificationCodes)
        XCTAssertEqual(session.workspace.selectedCollection, .verificationCodes)
        XCTAssertNil(session.workspace.selectedGroupID)
        XCTAssertTrue(commands.isShowing(.verificationCodes))
        commands.show(.allEntries)
        XCTAssertTrue(commands.isShowing(.allEntries))
        XCTAssertFalse(commands.isShowing(.verificationCodes))
        commands.show(.passkeys)
        XCTAssertTrue(commands.isShowing(.passkeys))
        XCTAssertEqual(MacEntryListSnapshot.mode(session: session), .collection(.passkeys))
        session.workspace.selectedGroupID = tree.work.id
        XCTAssertFalse(commands.isShowing(.allEntries))
    }

    func testTheInlineEditorFreezesListChangingCommandsButNotSortOrSettings() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        session.workspace.selectedEntryID = tree.first.id
        XCTAssertTrue(commands.canShowCollection)
        XCTAssertTrue(commands.canDuplicate)
        XCTAssertTrue(commands.canMoveToGroup)

        presentation.beginEntryEdit(entryID: tree.first.id, in: session)
        XCTAssertNotNil(presentation.entryEditor)
        XCTAssertFalse(commands.canShowCollection, "Switching lists would clear the edited selection")
        XCTAssertFalse(commands.canDuplicate)
        XCTAssertFalse(commands.canMoveToGroup)
        commands.show(.allEntries)
        XCTAssertNil(session.workspace.selectedCollection)
        commands.moveToGroup()
        XCTAssertNil(presentation.pendingMove)
        XCTAssertTrue(commands.canSort)
        XCTAssertTrue(commands.canShowDatabaseSettings)

        presentation.closeEntryEditor()
        XCTAssertTrue(commands.canShowCollection)
        XCTAssertTrue(commands.canMoveToGroup)
        XCTAssertNil(MacWorkspaceCommands(session: nil, presentation: presentation).save(), "Not the command target")
    }

    func testDuplicateFollowsTheRowMenuGateAndSelectsInPlaceInSearch() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertFalse(commands.canDuplicate, "Nothing selected")

        session.workspace.selectedEntryID = tree.first.id
        XCTAssertTrue(commands.canDuplicate)
        commands.duplicate()
        XCTAssertNotNil(presentation.entryEditor)
        XCTAssertFalse(presentation.selectsCreatedEntryInPlace, "The group column reveals the copy")
        XCTAssertFalse(commands.canDuplicate, "One editor at a time")
        presentation.closeEntryEditor()

        session.searchText = "First"
        session.workspace.selectedEntryID = tree.first.id
        commands.duplicate()
        XCTAssertTrue(presentation.selectsCreatedEntryInPlace)
        presentation.closeEntryEditor()
        session.searchText = ""

        session.workspace.setEntrySelection([tree.first.id, tree.second.id])
        XCTAssertFalse(commands.canDuplicate, "Several picked entries are not one entry")
        session.workspace.endEntrySelection()
        session.workspace.selectedGroupID = tree.recycleBin.id
        session.workspace.selectedEntryID = tree.gone.id
        XCTAssertFalse(commands.canDuplicate, "A deleted entry comes back through Restore")
        commands.duplicate()
        XCTAssertNil(presentation.entryEditor)

        let (readOnly, readOnlyPresentation, readOnlyTree) = try await makeSession(readOnly: true)
        readOnly.workspace.selectedEntryID = readOnlyTree.first.id
        XCTAssertFalse(MacWorkspaceCommands(session: readOnly, presentation: readOnlyPresentation).canDuplicate)
    }

    func testMoveToGroupMovesThePickedEntriesOrTheSelectedOne() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertFalse(commands.canMoveToGroup)

        session.workspace.selectedEntryID = tree.first.id
        commands.moveToGroup()
        XCTAssertEqual(presentation.pendingMove?.id, PendingMove.entry(tree.first.id).id)
        presentation.pendingMove = nil

        let picked: Set<UUID> = [tree.first.id, tree.second.id]
        session.workspace.setEntrySelection(picked)
        commands.moveToGroup()
        XCTAssertEqual(presentation.pendingMove?.id, PendingMove.entries(picked).id)
        presentation.pendingMove = nil
        session.workspace.setEntrySelection([])
        XCTAssertFalse(commands.canMoveToGroup, "Selection mode with nothing picked")
        session.workspace.endEntrySelection()

        session.workspace.selectedGroupID = tree.recycleBin.id
        session.workspace.selectedEntryID = tree.gone.id
        XCTAssertFalse(commands.canMoveToGroup, "A deleted entry comes back through Restore")

        let (readOnly, readOnlyPresentation, readOnlyTree) = try await makeSession(readOnly: true)
        readOnly.workspace.selectedEntryID = readOnlyTree.first.id
        XCTAssertFalse(MacWorkspaceCommands(session: readOnly, presentation: readOnlyPresentation).canMoveToGroup)
    }

    func testMergeIntoEntryAsksForTheOneSelectedEntry() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertFalse(commands.canMergeEntry, "Nothing selected")

        session.workspace.selectedEntryID = tree.first.id
        XCTAssertTrue(commands.canMergeEntry)
        commands.mergeEntry()
        XCTAssertEqual(presentation.pendingMergeEntryID, tree.first.id)
        XCTAssertTrue(presentation.hasWorkspaceSheet)
        presentation.pendingMergeEntryID = nil

        session.workspace.setEntrySelection([tree.first.id, tree.second.id])
        XCTAssertFalse(commands.canMergeEntry, "One entry goes into another, so several have no direction")
        commands.mergeEntry()
        XCTAssertNil(presentation.pendingMergeEntryID)
        session.workspace.endEntrySelection()

        session.workspace.selectedGroupID = tree.recycleBin.id
        session.workspace.selectedEntryID = tree.gone.id
        XCTAssertFalse(commands.canMergeEntry)

        let (readOnly, readOnlyPresentation, readOnlyTree) = try await makeSession(readOnly: true)
        readOnly.workspace.selectedEntryID = readOnlyTree.first.id
        XCTAssertFalse(MacWorkspaceCommands(session: readOnly, presentation: readOnlyPresentation).canMergeEntry)
        XCTAssertThrowsError(try readOnly.mergeEntry(sourceID: readOnlyTree.first.id, into: readOnlyTree.second.id, takingFromSource: []))
        XCTAssertFalse(readOnly.isDirty)
    }

    func testSortCommandsWriteTheSessionAndDimWhileTheListIsEmpty() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertTrue(commands.canSort)
        commands.setSortOrder(.modifiedDate)
        commands.setSortAscending(false)
        XCTAssertEqual(session.sortOrder, .modifiedDate)
        XCTAssertFalse(session.sortAscending)

        session.workspace.selectedGroupID = tree.empty.id
        XCTAssertFalse(commands.canSort)
        commands.setSortOrder(.title)
        XCTAssertEqual(session.sortOrder, .modifiedDate, "A dimmed command does nothing")
    }

    func testDatabaseOrderDimsTheSortDirection() async throws {
        let (session, presentation, _) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        commands.setSortAscending(true)
        XCTAssertTrue(commands.canChooseSortDirection)

        commands.setSortOrder(.databaseOrder)
        XCTAssertEqual(session.sortOrder, .databaseOrder)
        XCTAssertFalse(commands.canChooseSortDirection)
        commands.setSortAscending(false)
        XCTAssertTrue(session.sortAscending, "Database Order has no direction to choose")
    }

    func testExpandAndCollapseAllGroupsDriveTheSidebarsFoldedGroups() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        let collapsible = MacSidebarSnapshot.make(session: session).collapsibleGroupIDs
        XCTAssertTrue(collapsible.isSuperset(of: [tree.root.id, tree.work.id]))
        XCTAssertFalse(collapsible.contains(tree.recycleBin.id), "Deleted Entries has no subgroups to fold")
        XCTAssertFalse(collapsible.contains(tree.servers.id), "A group without subgroups has nothing to fold")
        XCTAssertFalse(commands.canExpandAllGroups)
        XCTAssertTrue(commands.canCollapseAllGroups)

        commands.collapseAllGroups()
        XCTAssertEqual(presentation.collapsedGroupIDs, collapsible)
        XCTAssertFalse(commands.canCollapseAllGroups)
        XCTAssertTrue(commands.canExpandAllGroups)

        commands.expandAllGroups()
        XCTAssertEqual(presentation.collapsedGroupIDs, [])
        presentation.collapsedGroupIDs = [tree.work.id]
        XCTAssertTrue(commands.canExpandAllGroups)
        XCTAssertTrue(commands.canCollapseAllGroups)
    }

    func testSyncNowIsDimmedForALocalDatabaseAndSettingsOpensTheDetails() async throws {
        let (session, presentation, _) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertFalse(session.databaseReference.isCloudBacked)
        XCTAssertFalse(commands.canSyncNow, "Sync Now is dimmed for a database stored on this Mac")
        XCTAssertNil(commands.syncNow())

        XCTAssertTrue(commands.canShowDatabaseSettings)
        commands.showDatabaseSettings()
        XCTAssertTrue(presentation.isShowingDatabaseDetails)
    }

    func testImportRequiresAWritableUnfrozenIdleSessionAndExportWorksWhileLocked() async throws {
        let (session, presentation, _) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertTrue(commands.canImportPasswords)
        commands.importPasswords()
        XCTAssertTrue(presentation.passwordImport)
        presentation.passwordImport = false
        presentation.beginNewEntry(in: session)
        XCTAssertFalse(commands.canImportPasswords)
        commands.importPasswords()
        XCTAssertFalse(presentation.passwordImport)
        presentation.closeEntryEditor()
        XCTAssertTrue(commands.canExportDatabase)
        session.lockRequest(force: true)
        XCTAssertFalse(commands.canImportPasswords)
        XCTAssertTrue(commands.canExportDatabase)
        XCTAssertFalse(MacWorkspaceCommands(session: nil, presentation: presentation).canExportDatabase)
        let (readOnly, other, _) = try await makeSession(readOnly: true)
        XCTAssertFalse(MacWorkspaceCommands(session: readOnly, presentation: other).canImportPasswords)
    }

    func testImportIsDimmedWhileAGroupEditorOrAnotherWindowSheetIsUp() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        presentation.beginGroupEdit(groupID: tree.work.id, in: session)
        XCTAssertNotNil(presentation.groupEditor)
        XCTAssertFalse(commands.canImportPasswords)
        commands.importPasswords()
        XCTAssertFalse(presentation.passwordImport)
        presentation.groupEditor = nil
        commands.showDatabaseSettings()
        XCTAssertFalse(commands.canImportPasswords)
        presentation.isShowingDatabaseDetails = false
        XCTAssertTrue(commands.canImportPasswords)
    }

    func testTheOpenImportSheetIgnoresOnlyItsOwnRequest() async throws {
        let (session, presentation, _) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        commands.importPasswords()
        XCTAssertFalse(commands.canImportPasswords, "The menu item is dimmed while the sheet is up")
        XCTAssertTrue(commands.canRunPasswordImport, "The sheet's own request does not disable it")
        presentation.isShowingDatabaseDetails = true
        XCTAssertFalse(commands.canRunPasswordImport, "Another requested sheet still does")
        presentation.isShowingDatabaseDetails = false
        presentation.beginNewEntry(in: session)
        XCTAssertFalse(commands.canRunPasswordImport)
        presentation.closeEntryEditor()
        XCTAssertTrue(commands.canRunPasswordImport)
        session.lockRequest(force: true)
        XCTAssertFalse(commands.canRunPasswordImport)
    }

    func testMergeFromFileNeedsAWritableQuietSavedSessionAndKeepsImportOut() async throws {
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertTrue(commands.canMergeFromFile)
        commands.mergeFromFile()
        XCTAssertTrue(presentation.fileMerge)
        XCTAssertFalse(commands.canMergeFromFile, "The menu item is dimmed while the sheet is up")
        XCTAssertTrue(commands.canRunFileMerge, "The sheet's own request does not disable it")
        XCTAssertFalse(commands.canImportPasswords)
        presentation.fileMerge = false
        commands.importPasswords()
        XCTAssertFalse(commands.canMergeFromFile)
        presentation.passwordImport = false
        presentation.beginGroupEdit(groupID: tree.work.id, in: session)
        XCTAssertFalse(commands.canMergeFromFile)
        presentation.groupEditor = nil
        XCTAssertTrue(commands.canMergeFromFile)
        try session.applyEntryEdit(.createEntry(parentGroupID: tree.work.id, draft: EntryDraftPayload(title: "Unsaved", password: "synthetic")))
        XCTAssertFalse(commands.canMergeFromFile, "Unsaved changes come first")
        session.lockRequest(force: true)
        XCTAssertFalse(commands.canMergeFromFile)
        let (readOnly, other, _) = try await makeSession(readOnly: true)
        XCTAssertFalse(MacWorkspaceCommands(session: readOnly, presentation: other).canMergeFromFile)
    }

    func testExportToAnotherAppNeedsSomethingToExportAndAQuietUnlockedWindow() async throws {
        guard CredentialExportViewModel.isAvailable else { throw XCTSkip("Credential exchange needs macOS 26") }
        let (session, presentation, tree) = try await makeSession()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertEqual(commands.canExportToAnotherApp, CredentialExportViewModel.availableScope == .everything,
                       "Logins only before macOS 26.4, which exports passkeys alone")

        let passkey = ExchangedPasskey(
            itemTitle: "Example", relyingPartyID: "example.com", userName: "alice", userDisplayName: "Alice",
            credentialID: Data([1, 2, 3]), userHandle: Data([4, 5]),
            privateKey: P256.Signing.PrivateKey().derRepresentation
        )
        let batch = ExchangedCredentialBatch(sourceName: "Other App", passkeys: [passkey], items: [], otherCredentialCount: 0)
        let drafts = PasskeyImport.preview(of: batch, existing: []).items.map(\.draft)
        session.draft = try XCTUnwrap(session.draft).creatingEntries(drafts, inGroup: tree.work.id)
        XCTAssertEqual(session.passkeyEntries.count, 1)
        XCTAssertTrue(commands.canExportToAnotherApp)

        presentation.beginNewEntry(in: session)
        XCTAssertFalse(commands.canExportToAnotherApp, "Not with the editor open")
        presentation.closeEntryEditor()
        presentation.isShowingDatabaseDetails = true
        XCTAssertFalse(commands.canExportToAnotherApp, "Not under a sheet")
        presentation.isShowingDatabaseDetails = false
        XCTAssertTrue(commands.canExportToAnotherApp)
        session.lockRequest(force: true)
        XCTAssertFalse(commands.canExportToAnotherApp)
    }

    func testImportIsRefusedDuringAnInFlightSave() async throws {
        let gate = SaveGate()
        let (session, presentation, tree) = try await makeSession(save: { _, _, _, hash, _, _, _ in
            await gate.signalStarted()
            await gate.waitUntilOpen()
            return .saved(newSHA512: hash)
        })
        try session.createGroup(named: "Draft", in: tree.work.id)
        let save = Task { await session.saveHandlingError() }
        await gate.waitUntilStarted()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertFalse(commands.canImportPasswords)
        commands.importPasswords()
        XCTAssertFalse(presentation.passwordImport)
        await gate.open()
        await save.value
        XCTAssertTrue(commands.canImportPasswords)
    }

    func testDiscardPendingUploadNeedsAConflictAndNothingThatCouldRaceIt() async throws {
        let gate = SaveGate()
        let (session, presentation, tree) = try await makeSession(save: { _, _, _, hash, _, _, _ in
            await gate.signalStarted()
            await gate.waitUntilOpen()
            return .saved(newSHA512: hash)
        })
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertFalse(commands.canDiscardPendingUpload, "No pending upload conflict")

        var conflicts = 1
        presentation.pendingUploads = MacPendingUploads(counts: { _ in .init(waiting: 0, conflicts: conflicts) },
                                                        push: { _ in nil })
        XCTAssertTrue(commands.canDiscardPendingUpload)
        XCTAssertFalse(MacWorkspaceCommands(session: nil, presentation: presentation).canDiscardPendingUpload)

        presentation.isShowingDatabaseDetails = true
        XCTAssertFalse(commands.canDiscardPendingUpload, "Not under a sheet")
        presentation.isShowingDatabaseDetails = false
        presentation.beginNewEntry(in: session)
        XCTAssertFalse(commands.canDiscardPendingUpload, "Not with the editor open")
        presentation.closeEntryEditor()

        try session.createGroup(named: "Draft", in: tree.work.id)
        XCTAssertFalse(commands.canDiscardPendingUpload, "Not with unsaved changes")
        let save = Task { await session.saveHandlingError() }
        await gate.waitUntilStarted()
        XCTAssertFalse(commands.canDiscardPendingUpload, "Not while saving")
        await gate.open()
        await save.value
        XCTAssertTrue(commands.canDiscardPendingUpload)

        conflicts = 0
        XCTAssertFalse(commands.canDiscardPendingUpload)
        conflicts = 1
        session.lockRequest(force: true)
        XCTAssertFalse(commands.canDiscardPendingUpload, "A locked window discards from the Databases window")
    }

    func testDiscardPendingUploadIsRefusedReadOnlyAndUnderTheImportSheet() async throws {
        let (readOnly, readOnlyPresentation, _) = try await makeSession(readOnly: true)
        readOnlyPresentation.pendingUploads = MacPendingUploads(counts: { _ in .init(waiting: 0, conflicts: 1) },
                                                                push: { _ in nil })
        XCTAssertFalse(MacWorkspaceCommands(session: readOnly, presentation: readOnlyPresentation).canDiscardPendingUpload,
                       "The card shows no conflict in a read-only window")
        readOnly.lockRequest(force: true)

        let (session, presentation, _) = try await makeSession()
        presentation.pendingUploads = MacPendingUploads(counts: { _ in .init(waiting: 0, conflicts: 1) }, push: { _ in nil })
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertTrue(commands.canDiscardPendingUpload)
        presentation.passwordImport = true
        XCTAssertFalse(commands.canDiscardPendingUpload, "Not under the Import sheet")
    }

    func testExportIsDisabledWhenNoReadableCopyExists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".kdbx")
        try Data([1]).write(to: url)
        let reference = try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: false)
        try FileManager.default.removeItem(at: url)
        let session = DatabaseViewModel(databaseReference: reference)
        XCTAssertFalse(MacWorkspaceCommands(session: session, presentation: MacWorkspacePresentation()).canExportDatabase)
    }

    // MARK: - Helpers

    private func assertDisabled(_ commands: MacWorkspaceCommands, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(commands.canShowCollection, file: file, line: line)
        XCTAssertFalse(commands.isShowing(.allEntries), file: file, line: line)
        XCTAssertFalse(commands.canDuplicate, file: file, line: line)
        XCTAssertFalse(commands.canMoveToGroup, file: file, line: line)
        XCTAssertFalse(commands.canSort, file: file, line: line)
        XCTAssertFalse(commands.canCollapseAllGroups, file: file, line: line)
        XCTAssertFalse(commands.canSyncNow, file: file, line: line)
        XCTAssertFalse(commands.canDiscardPendingUpload, file: file, line: line)
        XCTAssertFalse(commands.canShowDatabaseSettings, file: file, line: line)
        XCTAssertFalse(commands.canChangeMasterKey, file: file, line: line)
        XCTAssertFalse(commands.canExportToAnotherApp, file: file, line: line)
    }

    private func makeSession(readOnly: Bool = false,
                             save: @escaping DatabaseViewModel.LocalSaveOperation = { _, _, _, hash, _, _, _ in .saved(newSHA512: hash) }) async throws -> (DatabaseViewModel, MacWorkspacePresentation, Tree) {
        let url = try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self))
        var reference = try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: false)
        reference.isReadOnly = readOnly
        let session = DatabaseViewModel(databaseReference: reference, localSaveOperation: save,
            quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false })
        await session.unlock(password: "testpassword123")
        XCTAssertEqual(session.state, .unlocked)
        addTeardownBlock { @MainActor in session.lockRequest(force: true) }
        let key = try XCTUnwrap(session.sessionKey)
        let tree = try Tree(key: key)
        session.draft = DatabaseDraft(rootGroup: tree.root, meta: KPMeta(recycleBin: .group(tree.recycleBin.id)),
                                      sessionKey: key)
        session.workspace.selectedGroupID = tree.work.id
        return (session, MacWorkspacePresentation(), tree)
    }
}
#endif
