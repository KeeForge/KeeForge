import CryptoKit
import XCTest
import KDBXKit
@testable import KeeForge

/// AutoFill saves the Mac extension can only write to the shared copy (#182):
/// the store that keeps them, the save that records them, and the app-side
/// merge that carries them into the database file.
@MainActor
final class PendingLocalSaveTests: XCTestCase {
    private let fixturePassword = "testpassword123"

    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await CredentialIdentityStoreManager.waitForPendingMutations()
    }

    override func tearDown() async throws {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        try await super.tearDown()
    }

    func testMovedPendingSourceDefersRenewalUntilMergeAndLeavesFutureSaveAndRekeyUsable() async throws {
        try await exerciseMovedPendingRenewal(sourceAfterRenewal: false)
    }

    func testSourceArrivingAfterDurableRenewalMergesWithoutPublishingOldReadKeys() async throws {
        try await exerciseMovedPendingRenewal(sourceAfterRenewal: true)
    }

    func testLockAfterBookmarkOnlyProofCannotPromoteReferenceOrConsumeSources() async throws {
        try await exerciseMovedPendingRenewal(sourceAfterRenewal: true, lockDuringReconciliation: true)
    }

    func testNewSourceEpochAfterRenewalRequiresRecoveryWithoutAutomaticMergeRetry() async throws {
        try await exerciseMovedPendingRenewal(sourceAfterRenewal: true, initializeEpochBeforeRenewal: false)
    }

    private func exerciseMovedPendingRenewal(sourceAfterRenewal: Bool, lockDuringReconciliation: Bool = false,
        initializeEpochBeforeRenewal: Bool = true) async throws {
        let previousInterval = SettingsService.quickUnlockPasswordInterval
        SettingsService.quickUnlockPasswordInterval = .always
        defer { SettingsService.quickUnlockPasswordInterval = previousInterval }
        let oldURL = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: oldURL)
        let original = try Data(contentsOf: oldURL)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "Pending Before Renewal")) }
        let source: PendingLocalSaveStore.PendingSave?
        if sourceAfterRenewal {
            source = nil
            if initializeEpochBeforeRenewal {
                let token = try PendingLocalSaveStore.admit([], for: reference.id,
                    target: PendingLocalSaveStore.targetIdentity(at: oldURL), baseline: FileDigest.sha512(original),
                    masterKeyChangedAt: nil, purpose: .ordinarySave)
                XCTAssertEqual(PendingLocalSaveStore.releaseAfterProvenNoReplacement(token), .resolved)
            }
        } else { source = try seedAcceptedSource(pending, for: reference.id) }
        let moved = oldURL.deletingLastPathComponent().appendingPathComponent("moved-with-pending.kdbx")
        try FileManager.default.moveItem(at: oldURL, to: moved)
        let encryptions = PendingEffectCounter()
        let replacements = PendingEffectCounter()
        let registryPublications = PendingEffectCounter()
        let policyChecks = PendingEffectCounter()
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let reconcileReady = lockDuringReconciliation ? expectation(description: "bookmark-only proof completed off actor") : nil
        let releaseReconciliation = DispatchSemaphore(value: 0)
        let coordinates = PendingEffectCounter()
        let publicationLive = DatabaseListStore.KeyCommitPublicationIO()
        var publication = publicationLive
        publication.coordinate = { target, registry, accessor in
            coordinates.increment()
            try publicationLive.coordinate(target, registry, accessor)
            if lockDuringReconciliation, coordinates.count == 2 {
                reconcileReady?.fulfill()
                guard releaseReconciliation.wait(timeout: .now() + 15) == .success else { throw CancellationError() }
            }
        }
        let live = LocalDatabaseSaver.Environment.live
        let vm = DatabaseViewModel(databaseReference: reference, localDatabaseReadOperation: { ref in
            var io = DurableFileWriteIO()
            io.afterPublication = { _ in registryPublications.increment() }
            let read = try await DatabaseViewModel.readLocalDatabase(reference: ref,
                resolveBookmark: { _ in (moved, true) }, bookmarkRenewalIO: io)
            if sourceAfterRenewal {
                let renewal = try XCTUnwrap(read.bookmarkRenewal)
                XCTAssertEqual(renewal.before, reference)
                XCTAssertEqual(DatabaseListStore.databases.first { $0.id == ref.id }, renewal.after)
                // The real read and renewal have returned and released their locks before the other writer runs.
                try await Task.detached {
                    let cache = PendingLocalSaveStore.sharedCopyURL(for: reference.id)
                    let prepared = try PendingLocalSaveStore.prepareSource(pending, for: reference.id,
                        baseCacheSHA512: FileDigest.sha512(Data(contentsOf: cache)))
                    try writeAtomicallyAndDurably(pending, to: cache, directoryAnchor: AppGroupContainer.url)
                    guard PendingLocalSaveStore.activateSource(prepared) == .accepted else {
                        throw PendingLocalSaveStore.OwnershipError.recoveryRequired
                    }
                }.value
            } else {
                XCTAssertNil(read.bookmarkRenewal, "A pending source must defer the actual registry CAS, not only its RAM application")
                XCTAssertEqual(DatabaseListStore.databases.first { $0.id == ref.id }?.bookmarkData, reference.bookmarkData)
            }
            return read
        }, localPublicationFailure: { trace.record($0, $1) }, localReadPublicationIO: publication, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
            var environment = live
            environment.localPublicationFailure = { trace.record($0, $1) }
            environment.encryptDraft = { draft, key, header, policy in
                encryptions.increment()
                return try live.encryptDraft(draft, key, header, policy)
            }
            environment.replaceFileAtomically = { bytes, url, baseline, authorization in
                replacements.increment()
                return try live.replaceFileAtomically(bytes, url, baseline, authorization)
            }
            let result = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
            switch result {
            case .saved(_, _, let receipt), .committedWithoutConfirmedDurability(_, _, let receipt, _):
                let installedIdentity = try PendingLocalSaveStore.targetIdentity(at: moved)
                let installedBytes = try Data(contentsOf: moved)
                trace.recordObservation("real-save-known targetDurable=\(receipt?.targetDurabilityConfirmed == true) targetIdentityMatches=\(receipt?.installedTarget == installedIdentity) ciphertextMatches=\(receipt?.encryptedSnapshot == installedBytes) originalLocationResolves=\(LocalDatabaseSaver.resolveLocation(for: ref, renewBookmark: false) != nil) crypto=\(encryptions.count) replace=\(replacements.count)")
            case .indeterminate: trace.recordObservation("real-save-indeterminate")
            case .conflict: trace.recordObservation("real-save-conflict")
            }
            return result
        }, localReadKeyPersistOperation: { keys, ref, entered in
            policyChecks.increment()
            let result = QuickUnlockKeychain.persistKeychainItems(keys, for: ref, masterKeyEntered: entered)
            XCTAssertTrue(result == .notStored, "Always requires the password; the production policy must not store keys")
            return result == .stored
        })
        defer { vm.lock() }
        var phase = "unlock-and-pending-merge"
        do {
            if let reconcileReady {
                let finished = expectation(description: "complete original unlock task after lock")
                let password = fixturePassword
                let unlocking = Task { defer { finished.fulfill() }; await vm.unlock(password: password) }
                let entered = await XCTWaiter.fulfillment(of: [reconcileReady], timeout: 120)
                vm.lock()
                unlocking.cancel()
                releaseReconciliation.signal()
                let joined = await XCTWaiter.fulfillment(of: [finished], timeout: 30)
                guard joined == .completed else {
                    XCTFail("Bookmark reconciliation task did not terminate after lock/cancel/release; stage=join timeout=30")
                    // Do not tear down the shared store under an unquiesced test worker.
                    fatalError("Unquiesced bookmark reconciliation test task")
                }
                await unlocking.value
                XCTAssertEqual(entered, .completed)
                XCTAssertEqual(vm.state, .locked)
                XCTAssertEqual(vm.databaseReference.bookmarkData, reference.bookmarkData)
                XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
                XCTAssertEqual(try Data(contentsOf: moved), original)
                XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), pending)
                XCTAssertEqual(policyChecks.count, 0)
                XCTAssertEqual(encryptions.count, 0)
                XCTAssertEqual(replacements.count, 0)
                return
            }
            await vm.unlock(password: fixturePassword)
            XCTAssertEqual(vm.state, .unlocked, trace.summary)
            if sourceAfterRenewal, !initializeEpochBeforeRenewal {
                XCTAssertEqual(vm.pendingUploadMergeFailure, .localSourceRecovery, trace.summary)
                XCTAssertEqual(vm.databaseReference.bookmarkData, reference.bookmarkData)
                XCTAssertNotEqual(DatabaseListStore.databases.first { $0.id == reference.id }?.bookmarkData, reference.bookmarkData)
                await vm.mergePendingLocalSaves()
                await vm.mergePendingLocalSaves()
                let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
                XCTAssertEqual(recovery.receipts.count, 1)
                XCTAssertNil(recovery.admission)
                XCTAssertEqual(try Data(contentsOf: moved), original)
                XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), pending)
                XCTAssertEqual(policyChecks.count, 0)
                XCTAssertEqual(encryptions.count, 0)
                XCTAssertEqual(replacements.count, 0)
                return
            }
            XCTAssertNil(vm.pendingUploadMergeFailure, trace.summary)
            XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
            XCTAssertTrue(try PendingLocalSaveStore.recovery(for: reference.id).receipts.isEmpty)
            XCTAssertTrue(try PendingLocalSaveStore.recovery(for: reference.id).entries.isEmpty)
            if let source { XCTAssertFalse(FileManager.default.fileExists(atPath: source.fileURL.path)) }
            XCTAssertTrue(vm.rootGroup?.allEntries.contains { $0.title == "Pending Before Renewal" } == true)
            XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), try Data(contentsOf: moved))
            XCTAssertEqual(vm.databaseReference.bookmarkData, DatabaseListStore.databases.first { $0.id == reference.id }?.bookmarkData)
            let installedLocation = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: vm.databaseReference, renewBookmark: false),
                "The committed bookmark must still locate the replacement after its original grant ends")
            XCTAssertEqualFilePaths(installedLocation, moved)
            XCTAssertEqual(registryPublications.count, sourceAfterRenewal ? 1 : 0)
            XCTAssertEqual(encryptions.count, 1)
            XCTAssertEqual(replacements.count, 1)
            XCTAssertEqual(policyChecks.count, sourceAfterRenewal ? 0 : 1)
            await vm.mergePendingLocalSaves()
            XCTAssertEqual(encryptions.count, 1)
            try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
                draft: EntryDraftPayload(title: "Explicit After Deferred Renewal", password: "preserved")))
            phase = "explicit-save"
            try await vm.save()
            phase = "explicit-rekey"
            try await vm.changeMasterKey(newPassword: "new key after pending merge", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            XCTAssertEqual(encryptions.count, 3)
            XCTAssertEqual(replacements.count, 3)
            XCTAssertFalse(KeychainService.hasStoredKey(for: reference.id))
            XCTAssertFalse(KeychainService.hasExpressUnlockKey(for: reference.id))
            let current = vm.databaseReference
            let installed = try Data(contentsOf: moved)
            XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: current)), installed)
            phase = "fresh-idle-read"
            let fresh = try await DatabaseViewModel.readLocalDatabase(reference: current,
                resolveBookmark: { _ in (moved, true) })
            let renewal = try XCTUnwrap(fresh.bookmarkRenewal, "Idle fresh read may now mint its actual durable receipt")
            XCTAssertEqual(renewal.before, current)
            XCTAssertEqual(DatabaseListStore.databases.first { $0.id == current.id }, renewal.after)
            let opened = try KDBXParser.parse(data: fresh.data, password: "new key after pending merge",
                sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .mainApp)
            XCTAssertTrue(opened.allEntries.contains { $0.title == "Pending Before Renewal" })
            XCTAssertTrue(opened.allEntries.contains { $0.title == "Explicit After Deferred Renewal" })
            XCTAssertEqual(fresh.data, installed)
            XCTAssertEqual(encryptions.count, 3)
            XCTAssertEqual(replacements.count, 3)
        } catch {
            XCTFail(trace.failure(error, at: phase))
            throw error
        }
    }

    func testRenewalDefersForRecordedAndFilesystemSourcesAndUnresolvedOwnership() throws {
        for mode in ["eligible", "provisional", "foreign-file", "source-at-CAS", "owner-read-failure", "admission", "retirement", "removal"] {
            let old = try makeScratchDatabaseCopy()
            let reference = try DatabaseListStore.add(url: old)
            let bytes = try Data(contentsOf: old)
            let moved = old.deletingLastPathComponent().appendingPathComponent("deferred-\(mode).kdbx")
            try FileManager.default.moveItem(at: old, to: moved)
            let owner = ownerRecordURL(for: reference.id)
            let cache = DatabaseListStore.cacheLocation(for: reference)
            switch mode {
            case "eligible": _ = try seedAcceptedSource(bytes, for: reference.id)
            case "provisional":
                _ = try PendingLocalSaveStore.prepareSource(bytes, for: reference.id, masterKeyChangedAt: nil,
                    baseCacheSHA512: FileDigest.sha512(bytes))
                XCTAssertTrue(try PendingLocalSaveStore.recovery(for: reference.id).sourcePublicationPending)
            case "foreign-file":
                let directory = AppGroupContainer.url.appendingPathComponent("pending-local-saves/\(reference.id.uuidString)")
                try createDurableDirectory(at: directory, anchor: AppGroupContainer.url)
                try writeAtomicallyAndDurably(bytes, to: directory.appendingPathComponent("foreign.kdbx"), directoryAnchor: AppGroupContainer.url)
            case "owner-read-failure":
                try FileManager.default.createDirectory(at: owner, withIntermediateDirectories: false)
                XCTAssertThrowsError(try Data(contentsOf: owner))
                XCTAssertThrowsError(try PendingLocalSaveStore.captureCacheReadLease(for: reference))
            case "admission", "source-at-CAS":
                let token = try PendingLocalSaveStore.admit([], for: reference.id,
                    target: PendingLocalSaveStore.targetIdentity(at: moved), baseline: FileDigest.sha512(bytes),
                    masterKeyChangedAt: nil, purpose: .ordinarySave)
                if mode == "source-at-CAS" { XCTAssertEqual(PendingLocalSaveStore.releaseAfterProvenNoReplacement(token), .resolved) }
            case "retirement":
                let writes = PendingEffectCounter()
                var storage = PendingLocalSaveStore.StorageIO()
                storage.fileIO = { _ in
                    writes.increment()
                    var writer = DurableFileWriteIO()
                    if writes.count == 2 { writer.write = { _, _, _ in 0 } }
                    return writer
                }
                XCTAssertEqual(try PendingLocalSaveStore.discard(PendingLocalSaveStore.recovery(for: reference.id), io: storage), .retainedForRecovery)
                XCTAssertNotNil(try PendingLocalSaveStore.recovery(for: reference.id).retirementID)
            default: DatabaseListStore.remove(id: reference.id)
            }
            let registry = AppGroupContainer.url.appendingPathComponent("database-list.json")
            let registryBefore = try Data(contentsOf: registry)
            let cacheBefore: Data?
            if mode == "removal" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
                cacheBefore = nil
            } else { cacheBefore = try Data(contentsOf: cache) }
            var receipt: DatabaseListStore.DatabaseBookmarkRenewal?
            let result = DatabaseListStore.locateDatabaseFile(for: reference, resolveBookmark: { _ in (moved, true) },
                beforeBookmarkRenewal: {
                    if mode == "source-at-CAS" { _ = try self.seedAcceptedSource(bytes, for: reference.id) }
                }, onBookmarkRenewal: { receipt = $0 })
            guard case .available(let url)? = result else { XCTFail("Deferred renewal must preserve valid reading: \(mode)"); continue }
            XCTAssertEqualFilePaths(url, moved)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertNil(receipt, mode)
            XCTAssertEqual(try Data(contentsOf: registry), registryBefore, mode)
            if let cacheBefore { XCTAssertEqual(try Data(contentsOf: cache), cacheBefore, mode) }
            else { XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path), mode) }
            if mode == "source-at-CAS" { XCTAssertEqual(try PendingLocalSaveStore.recovery(for: reference.id).receipts.count, 1) }
        }
    }

    func testUnreadableSourceDoesNotHideHealthyExportAndCanBeDeliberatelyDiscarded() throws {
        let id = UUID()
        let blocked = try seedAcceptedSource(Data("blocked ciphertext".utf8), for: id)
        let healthy = try seedAcceptedSource(Data("healthy ciphertext".utf8), for: id)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: blocked.fileURL.path) }
        guard (try? Data(contentsOf: blocked.fileURL)) == nil else { throw XCTSkip("This host bypasses POSIX read denial") }
        let snapshot = try PendingLocalSaveStore.recovery(for: id)
        XCTAssertEqual(snapshot.entries.count, 2)
        XCTAssertEqual(snapshot.entries.filter { $0.receipt == nil }.count, 1)
        XCTAssertTrue(snapshot.needsRecovery)
        let receipt = try XCTUnwrap(snapshot.receipts.first)
        XCTAssertEqual(try PendingLocalSaveStore.export(receipt, for: id), Data("healthy ciphertext".utf8))
        try PendingLocalSaveStore.discard(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blocked.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: healthy.fileURL.path))
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: id))
    }

    func testUnreadableOwnerCanBeResolvedByItsExactIdentityWithoutReadingItsBytes() throws {
        let id = UUID()
        let source = try seedAcceptedSource(Data("encrypted".utf8), for: id)
        let owner = AppGroupContainer.url.appendingPathComponent("pending-local-save-owners/\(id.uuidString)/owner.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: owner.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: owner.path) }
        guard (try? Data(contentsOf: owner)) == nil else { throw XCTSkip("This host bypasses POSIX read denial") }
        let snapshot = try PendingLocalSaveStore.recovery(for: id)
        XCTAssertTrue(snapshot.ownerUnavailable)
        XCTAssertEqual(try PendingLocalSaveStore.export(XCTUnwrap(snapshot.receipts.first), for: id), Data("encrypted".utf8))
        try PendingLocalSaveStore.discard(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.fileURL.path))
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: id))
    }

    func testSameCiphertextAtADifferentInodeDoesNotSatisfyReceiptOrDiscardConsent() throws {
        let id = UUID()
        let bytes = Data("same encrypted bytes".utf8)
        let source = try seedAcceptedSource(bytes, for: id)
        let snapshot = try PendingLocalSaveStore.recovery(for: id)
        let receipt = try XCTUnwrap(snapshot.receipts.first)
        try bytes.write(to: source.fileURL, options: .atomic)
        XCTAssertThrowsError(try PendingLocalSaveStore.export(receipt, for: id))
        XCTAssertThrowsError(try PendingLocalSaveStore.discard(snapshot))
        XCTAssertEqual(try Data(contentsOf: source.fileURL), bytes)
    }

    func testForegroundRefreshObservesAnExternalLegacySourceWhileTheSessionRemainsLocked() async throws {
        let id = UUID()
        let recovery = PendingLocalRecoveryViewModel(databaseID: id)
        await recovery.refresh()
        XCTAssertTrue(try XCTUnwrap(recovery.snapshot).entries.isEmpty)
        let directory = AppGroupContainer.url.appendingPathComponent("pending-local-saves/\(id.uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Another process sends no Foundation NotificationCenter event to this process.
        try Data("external encrypted source".utf8).write(to: directory.appendingPathComponent("20261113-120000-000001.kdbx"))
        await recovery.becameActive()
        let snapshot = try XCTUnwrap(recovery.snapshot)
        XCTAssertEqual(snapshot.receipts.count, 1)
        XCTAssertEqual(try PendingLocalSaveStore.export(XCTUnwrap(snapshot.receipts.first), for: id), Data("external encrypted source".utf8))
    }

    func testCreatedPayloadAndOwnerFilesKeepPrivatePermissionsAndIOSCompleteProtection() throws {
        let id = UUID()
        let source = try seedAcceptedSource(Data("encrypted snapshot".utf8), for: id)
        XCTAssertFalse(try PendingLocalSaveStore.revokeForRemoval(id))
        let removedID = UUID()
        XCTAssertTrue(try PendingLocalSaveStore.revokeForRemoval(removedID))
        let owner = AppGroupContainer.url.appendingPathComponent("pending-local-save-owners/\(id.uuidString)")
        let tombstone = AppGroupContainer.url.appendingPathComponent("pending-local-save-owners/\(removedID.uuidString)/.tombstone")
        let files = [source.fileURL, owner.appendingPathComponent("owner.json"), tombstone, owner.appendingPathComponent(".lock")]
        for file in files {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, file.lastPathComponent)
        }
        XCTAssertEqual(try Data(contentsOf: source.fileURL), Data("encrypted snapshot".utf8))
        #if os(iOS)
        func protection(_ file: URL) throws -> String? {
            let raw = try FileManager.default.attributesOfItem(atPath: file.path)[.protectionKey]
            if let value = raw as? FileProtectionType { return value.rawValue }
            if let value = raw as? String { return value }
            guard raw == nil else { throw CocoaError(.fileReadCorruptFile) }
            return nil
        }
        let control = owner.appendingPathComponent("protection-control")
        defer { try? FileManager.default.removeItem(at: control) }
        try Data("independent complete protection".utf8).write(to: control, options: [.atomic, .completeFileProtection])
        let controlProtection = try protection(control)
        let actual = try files.map(protection)
        #if targetEnvironment(simulator)
        if controlProtection == nil, actual.allSatisfy({ $0 == nil }) {
            throw XCTSkip("Simulator exposes no protection attribute even for an independent complete-protection write; modes/bytes were verified, device class-A validation remains required")
        }
        #endif
        XCTAssertEqual(controlProtection, FileProtectionType.complete.rawValue)
        for (file, value) in zip(files, actual) { XCTAssertEqual(value, FileProtectionType.complete.rawValue, file.lastPathComponent) }
        #endif
    }

    func testDurableWritesCreateMissingDirectoriesUnderAnAnchorReachedThroughASymlink() throws {
        let layout = try makeSymlinkedAnchor()
        let owner = "pending-local-save-owners/\(UUID().uuidString)"
        try createDurableDirectory(at: layout.linked.appendingPathComponent(owner, isDirectory: true), anchor: layout.linked)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.real.appendingPathComponent(owner).path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        let cache = layout.linked.appendingPathComponent("cloud-cache/webdav/\(UUID().uuidString)/Database.kdbx")
        try writeAtomicallyAndDurably(Data("encrypted cache".utf8), to: cache, directoryAnchor: layout.linked)
        XCTAssertEqual(try Data(contentsOf: cache), Data("encrypted cache".utf8))
    }

    func testSymlinkResolutionKeepsAMissingPathUnderItsResolvedAncestor() throws {
        let layout = try makeSymlinkedAnchor()
        let root = resolvingSymlinks(layout.linked)
        XCTAssertEqual(root.path, layout.linked.resolvingSymlinksInPath().path)
        let missing = resolvingSymlinks(layout.linked.appendingPathComponent("pending-local-save-owners/owner.json"))
        XCTAssertEqual(missing.pathComponents, root.pathComponents + ["pending-local-save-owners", "owner.json"])
    }

    /// 1.24 b93 on an iPhone upgraded from 1.23: a database with no owner record yet opened into
    /// "Couldn't Merge Changes" and an owner-unavailable recovery that Discard could not clear.
    func testDatabaseWithoutAnOwnerRecordOpensWithoutRecoveryInADeviceSpelledContainer() async throws {
        let container = try makePrivateSpelledContainer()
        AppGroupContainer.containerOverrideForTesting = container
        DatabaseListStore.clearAll()
        defer {
            DatabaseListStore.clearAll()
            AppGroupContainer.containerOverrideForTesting = nil
        }
        let reference = try DatabaseListStore.add(url: makeScratchDatabaseCopy())
        // 1.23 kept no owner records, so an upgraded database has none.
        try? FileManager.default.removeItem(at: ownerRecordURL(for: reference.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownerRecordURL(for: reference.id).path))

        let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertFalse(recovery.ownerUnavailable, "\(recovery.ownerObservation)")
        XCTAssertFalse(recovery.needsRecovery)

        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertNil(vm.pendingUploadMergeFailure)
        _ = await vm.mergePendingLocalSaves()
        XCTAssertNil(vm.pendingUploadMergeFailure)

        try vm.applyEntryEdit(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(vm.rootGroup)),
            draft: EntryDraftPayload(title: "First Save After Upgrade", password: "secret")))
        try await vm.save()
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownerRecordURL(for: reference.id).path))
        XCTAssertFalse(try PendingLocalSaveStore.recovery(for: reference.id).needsRecovery)
        vm.lock()
    }

    /// #478: the Mac settings sheet reads the file after every save, which renews its bookmark in the list while the
    /// check for pending saves runs. That warned "Couldn't Merge Changes" with nothing pending.
    func testABookmarkRenewedDuringTheCheckForPendingSavesIsNotRecovery() async throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        let failure = try await whileRenewingBookmark(of: reference, at: url) {
            _ = await vm.mergePendingLocalSaves()
            return vm.pendingUploadMergeFailure.map { "\($0)" }
        }
        XCTAssertNil(failure)
        XCTAssertFalse(try PendingLocalSaveStore.recovery(for: reference.id).needsRecovery)
        vm.lock()
    }

    /// #478: the same renewal must not refuse a save before it writes.
    func testABookmarkRenewedWhileASaveStartsDoesNotRefuseTheSave() async throws {
        struct ReachedTheWriter: Error {}
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let vm = DatabaseViewModel(databaseReference: reference, localSaveOperation: { _, _, _, _, _, _, _ in throw ReachedTheWriter() })
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Edit")
        let refusal = try await whileRenewingBookmark(of: reference, at: url) {
            do { try await vm.save() } catch is ReachedTheWriter { return nil } catch { return "\(error)" }
            return "saved without writing"
        }
        XCTAssertNil(refusal)
        XCTAssertTrue(vm.isDirty)
        vm.lock()
    }

    /// Following a renewal must not hide another app's change to the same file: the save still finds the conflict.
    func testAnOutsideChangeThatArrivesWithARenewedBookmarkIsStillAConflict() async throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let outside = try makeVariantData(of: Data(contentsOf: url)) { $0.entries.append(KPEntry(title: "Outside Change")) }
        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Edit")
        try outside.write(to: url, options: .atomic)
        var conflicts = 0
        let overwrite = try await whileRenewingBookmark(of: reference, at: url) {
            // A refused save is safe as well; writing over the change is not.
            do { try await vm.save() } catch {}
            if vm.saveConflict != nil { conflicts += 1 }
            return vm.isDirty ? nil : "saved over the outside change"
        }
        XCTAssertNil(overwrite)
        XCTAssertGreaterThan(conflicts, 0)
        XCTAssertEqual(try Data(contentsOf: url), outside)
        vm.lock()
    }

    /// Repeats `body` until the file has been replaced and its bookmark renewed 30 times; returns its first failure.
    private func whileRenewingBookmark(of reference: DatabaseReference, at url: URL, _ body: () async -> String?) async throws -> String? {
        let bytes = try Data(contentsOf: url)
        let renewals = PendingEffectCounter()
        let renewing = Task.detached {
            while !Task.isCancelled {
                try? bytes.write(to: url, options: .atomic) // the same contents in a new file, as a save leaves
                if let row = DatabaseListStore.databases.first(where: { $0.id == reference.id }) {
                    _ = DatabaseListStore.locateDatabaseFile(for: row, onBookmarkRenewal: { _ in renewals.increment() })
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        var failure: String?
        let deadline = Date.now.addingTimeInterval(60)
        while failure == nil, renewals.count < 30, Date.now < deadline {
            failure = await body()
            // A renewal only tries the list lock, so back-to-back checks can keep it out for good.
            try await Task.sleep(for: .milliseconds(1))
        }
        renewing.cancel()
        await renewing.value
        if failure == nil { XCTAssertGreaterThanOrEqual(renewals.count, 30, "The bookmark was not renewed, so this proved nothing") }
        return failure
    }

    func testDurableDirectoryCreationStillRefusesPathsOutsideItsAnchor() throws {
        let layout = try makeSymlinkedAnchor()
        let outside = layout.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: layout.real.appendingPathComponent("escape"), withDestinationURL: outside)
        XCTAssertThrowsError(try createDurableDirectory(at: outside.appendingPathComponent("sibling"), anchor: layout.linked))
        XCTAssertThrowsError(try createDurableDirectory(at: layout.linked.appendingPathComponent("escape/new"), anchor: layout.linked))
        XCTAssertThrowsError(try createDurableDirectory(at: layout.real.appendingPathComponent("escape/new"), anchor: layout.real))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    func testHealthyPendingSourcesAllowConflictReloadButAdmissionStillBlocksIt() throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let bytes = try Data(contentsOf: url)
        let source = try seedAcceptedSource(bytes, for: reference.id)
        XCTAssertFalse(PendingLocalSaveStore.requiresConflictRecovery(for: reference))
        let snapshot = try PendingLocalSaveStore.recovery(for: reference.id)
        _ = try PendingLocalSaveStore.admit(snapshot.receipts, for: reference.id,
            target: LocalDatabaseSaver.captureTarget(for: reference), baseline: FileDigest.sha512(bytes), masterKeyChangedAt: nil)
        XCTAssertTrue(PendingLocalSaveStore.requiresConflictRecovery(for: reference))
        XCTAssertEqual(try Data(contentsOf: source.fileURL), bytes)
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
    }

    func testExclusiveSourceIdentityNeverReplacesAnExistingSnapshot() throws {
        let id = UUID()
        let sourceID = UUID()
        let first = try seedAcceptedSource(Data("A".utf8), for: id, sourceID: sourceID)
        XCTAssertThrowsError(try seedAcceptedSource(Data("B".utf8), for: id, sourceID: sourceID))
        XCTAssertEqual(try Data(contentsOf: first.fileURL), Data("A".utf8))
        XCTAssertEqual(PendingLocalSaveStore.saves(for: id).count, 1)
    }

    func testReceiptExportAndDiscardRefuseAnInPlaceMutatedSource() throws {
        let id = UUID()
        let first = try seedAcceptedSource(Data("A".utf8), for: id)
        let originalIdentity = try PendingLocalSaveStore.targetIdentity(at: first.fileURL)
        let snapshot = try PendingLocalSaveStore.recovery(for: id)
        let receipt = try XCTUnwrap(snapshot.receipts.first)
        let handle = try FileHandle(forWritingTo: first.fileURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("B".utf8))
        try handle.close()
        XCTAssertEqual(try PendingLocalSaveStore.targetIdentity(at: first.fileURL), originalIdentity)
        XCTAssertThrowsError(try PendingLocalSaveStore.export(receipt, for: id))
        XCTAssertThrowsError(try PendingLocalSaveStore.discard(snapshot))
        XCTAssertEqual(try Data(contentsOf: first.fileURL), Data("B".utf8))
    }

    func testSnapshotDiscardKeepsSourcesAddedAfterConfirmation() throws {
        let id = UUID()
        let first = try seedAcceptedSource(Data("A".utf8), for: id)
        let confirmed = try PendingLocalSaveStore.recovery(for: id)
        let later = try seedAcceptedSource(Data("B".utf8), for: id)
        try PendingLocalSaveStore.discard(confirmed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: later.fileURL), Data("B".utf8))
        assertSavesEqual(PendingLocalSaveStore.saves(for: id), [later])
    }

    func testSuccessfulRemovalFencesAReplacementAndPreventsSourceAndReferenceResurrection() throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let source = try seedAcceptedSource(Data("A".utf8), for: reference.id)
        let original = try Data(contentsOf: url)
        XCTAssertFalse(DatabaseListStore.remove(id: reference.id), "Ordinary removal is not consent to lose AutoFill changes")
        XCTAssertTrue(DatabaseListStore.databases.contains { $0.id == reference.id })
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertFalse(PendingLocalSaveStore.isRevoked(reference.id))
        let rejectedSnapshot = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertEqual(try PendingLocalSaveStore.export(XCTUnwrap(rejectedSnapshot.receipts.first), for: reference.id), Data("A".utf8))
        _ = try seedAcceptedSource(Data("late add".utf8), for: reference.id)
        XCTAssertEqual(try Data(contentsOf: source.fileURL), Data("A".utf8))
        try PendingLocalSaveStore.discard(PendingLocalSaveStore.recovery(for: reference.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.fileURL.path))
        XCTAssertFalse(PendingLocalSaveStore.isRevoked(reference.id))
        XCTAssertTrue(DatabaseListStore.remove(id: reference.id))
        XCTAssertTrue(PendingLocalSaveStore.isRevoked(reference.id))
        XCTAssertThrowsError(try LocalDatabaseSaver.replaceFileAtomically(
            Data("late replacement".utf8), at: url, expectedSHA512: FileDigest.sha512(original),
            authorization: .init(databaseID: reference.id)
        ))
        XCTAssertEqual(try Data(contentsOf: url), original)
        DatabaseListStore.testUpsert(reference)
        XCTAssertFalse(DatabaseListStore.databases.contains { $0.id == reference.id })
        XCTAssertThrowsError(try seedAcceptedSource(Data("stale add".utf8), for: reference.id))
    }

    func testUnknownOwnerVersionBlocksWritesButExactEncryptedExportAndExplicitDiscardRemainAvailable() throws {
        let id = UUID()
        let source = try seedAcceptedSource(Data("encrypted".utf8), for: id)
        let owner = AppGroupContainer.url.appendingPathComponent("pending-local-save-owners/\(id.uuidString)/owner.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: owner)) as? [String: Any])
        metadata["version"] = 999
        try JSONSerialization.data(withJSONObject: metadata, options: .sortedKeys).write(to: owner, options: .atomic)
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: id))
        XCTAssertThrowsError(try seedAcceptedSource(Data("new".utf8), for: id))
        let snapshot = try PendingLocalSaveStore.recovery(for: id)
        XCTAssertTrue(snapshot.ownerUnavailable)
        let receipt = try XCTUnwrap(snapshot.receipts.first)
        XCTAssertEqual(try PendingLocalSaveStore.export(receipt, for: id), Data("encrypted".utf8))
        try PendingLocalSaveStore.discard(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.fileURL.path))
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: id))
    }

    func testLegacyTimestampSourceStillProducesAnExactReceiptAndExportWithoutUnlocking() throws {
        let id = UUID()
        let directory = AppGroupContainer.url.appendingPathComponent("pending-local-saves/\(id.uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = try Data(contentsOf: makeScratchDatabaseCopy())
        let url = directory.appendingPathComponent("20261113-120000-000001.kdbx")
        try bytes.write(to: url, options: .atomic)
        let snapshot = try PendingLocalSaveStore.recovery(for: id)
        XCTAssertEqual(snapshot.receipts.count, 1)
        XCTAssertEqual(try PendingLocalSaveStore.export(XCTUnwrap(snapshot.receipts.first), for: id), bytes)
        XCTAssertEqual(PendingLocalSaveStore.saves(for: id).first?.fileURL.lastPathComponent, url.lastPathComponent)
    }

    func testAcceptedPublicationSyncFailureDoesNotPretendNothingChanged() throws {
        let id = UUID()
        let cache = PendingLocalSaveStore.sharedCopyURL(for: id)
        let bytes = try Data(contentsOf: makeScratchDatabaseCopy())
        try writeAtomicallyAndDurably(bytes, to: cache, directoryAnchor: AppGroupContainer.url)
        let prepared = try PendingLocalSaveStore.prepareSource(bytes, for: id, baseCacheSHA512: FileDigest.sha512(bytes))
        var io = PendingLocalSaveStore.StorageIO()
        io.fileIO = { _ in
            var writer = DurableFileWriteIO()
            writer.afterPublication = { _ in throw POSIXError(.EIO) }
            return writer
        }
        XCTAssertEqual(PendingLocalSaveStore.activateSource(prepared, io: io), .acceptedWithoutConfirmedDurability)
        assertSavesEqual(PendingLocalSaveStore.saves(for: id), [prepared.save], "Publication is visible despite its failed flush")
        XCTAssertEqual(try PendingLocalSaveStore.export(prepared.receipt, for: id), bytes)
    }

    func testAdmittedCrashBlocksBothSessionsAndNewAutomaticSourcesWithoutCallingSaver() async throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: url)
        let original = try Data(contentsOf: url)
        _ = try seedAcceptedSource(original, for: reference.id)
        let receipt = try XCTUnwrap(PendingLocalSaveStore.recovery(for: reference.id).receipts.first)
        let token = try PendingLocalSaveStore.admit([receipt], for: reference.id,
            target: LocalDatabaseSaver.captureTarget(for: reference), baseline: FileDigest.sha512(original), masterKeyChangedAt: nil)
        _ = try seedAcceptedSource(original, for: reference.id)
        let attempts = PendingEffectCounter()
        for _ in 0..<2 {
            let vm = DatabaseViewModel(databaseReference: reference, localSaveOperation: { _, _, _, _, _, _, _ in
                attempts.increment(); throw SaveError.saveContextUnavailable
            })
            await vm.unlock(password: fixturePassword)
            for _ in 0..<3 { _ = await vm.mergePendingLocalSaves() }
            XCTAssertEqual(vm.pendingUploadMergeFailure, .localSourceRecovery)
            vm.lock()
        }
        XCTAssertEqual(attempts.count, 0)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try PendingLocalSaveStore.recovery(for: reference.id).admission, token.admission)
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 2)
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
    }

    func testMergeRealPostReplaceWarningRetainsExactSourceAcrossActivationAndNewSession() async throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: url)
        let original = try Data(contentsOf: url)
        let source = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "Retained Source")) }
        try seedPendingSave(source, for: reference)
        let originalReceipt = try XCTUnwrap(PendingLocalSaveStore.recovery(for: reference.id).receipts.first)
        let encryptions = PendingEffectCounter()
        let replacements = PendingEffectCounter()
        let live = LocalDatabaseSaver.Environment.live
        var environment = live
        environment.encryptDraft = { draft, key, header, policy in
            encryptions.increment(); return try live.encryptDraft(draft, key, header, policy)
        }
        environment.replaceFileAtomically = { bytes, target, baseline, authorization in
            replacements.increment()
            var io = LocalDatabaseSaver.ReplacementIO()
            io.synchronize = { _ in throw POSIXError(.EIO) }
            return try LocalDatabaseSaver.replaceFileAtomically(bytes, at: target, expectedSHA512: baseline, authorization: authorization, io: io)
        }
        let configured = environment
        let operation: DatabaseViewModel.LocalSaveOperation = { draft, reference, key, baseline, reconciled, newKey, settings in
            try await LocalDatabaseSaver.save(draft: draft, reference: reference, compositeKey: key,
                openTimeSHA512: baseline, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: configured)
        }
        let first = DatabaseViewModel(databaseReference: reference, localSaveOperation: operation)
        await first.unlock(password: fixturePassword)
        let installed = try Data(contentsOf: url)
        XCTAssertTrue(try entryTitles(in: installed).contains("Retained Source"))
        XCTAssertEqual(first.openTimeSHA512, FileDigest.sha512(installed))
        XCTAssertEqual(first.pendingUploadMergeFailure, .localSaveDurability)
        for _ in 0..<3 { _ = await first.mergePendingLocalSaves() }
        first.lock()
        let second = DatabaseViewModel(databaseReference: reference, localSaveOperation: operation)
        await second.unlock(password: fixturePassword)
        _ = await second.mergePendingLocalSaves()
        second.lock()
        XCTAssertEqual(encryptions.count, 1)
        XCTAssertEqual(replacements.count, 1)
        XCTAssertEqual(try PendingLocalSaveStore.export(originalReceipt, for: reference.id), source)
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
        let consent = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertEqual(try PendingLocalSaveStore.discard(consent), .resolved)
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertEqual(try Data(contentsOf: url), installed)
        XCTAssertEqual(encryptions.count, 1)
    }

    func testDurableMergeClearPublishedWithoutFlushCannotResendConsumedReceipts() async throws {
        let setup = try makeAdmittedSave()
        let commit = try await replaceAdmittedTarget(reference: setup.reference, token: setup.token,
            context: setup.context, original: setup.original)
        let ownerURL = ownerRecordURL(for: setup.reference.id)
        let oldCheckpoint = try Data(contentsOf: ownerURL)
        let later = try seedAcceptedSource(setup.original, for: setup.reference.id)
        var io = PendingLocalSaveStore.StorageIO()
        io.fileIO = { _ in
            var writer = DurableFileWriteIO()
            writer.afterPublication = { _ in throw POSIXError(.EIO) }
            return writer
        }
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference, io: io), .resolvedVisibleWithoutConfirmedDurability)
        XCTAssertNil(try PendingLocalSaveStore.recovery(for: setup.reference.id).admission)
        XCTAssertFalse(FileManager.default.fileExists(atPath: setup.source.fileURL.path))
        assertSavesEqual(PendingLocalSaveStore.saves(for: setup.reference.id), [later])
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference), .retainedForRecovery, "A stale callback cannot resolve a new state")
        // A crash can revive the old checkpoint, but its durably removed sources stay missing.
        try writeAtomicallyAndDurably(oldCheckpoint, to: ownerURL)
        let restarted = try PendingLocalSaveStore.recovery(for: setup.reference.id)
        XCTAssertTrue(restarted.needsRecovery)
        XCTAssertTrue(restarted.entries.contains { $0.receipt == nil })
        XCTAssertEqual(try Data(contentsOf: later.fileURL), setup.original)
    }

    func testMergeCompletionKeepsBookmarkScopeThroughSourceRetirementAndRealCacheRefresh() async throws {
        let setup = try makeAdmittedSave()
        let cache = DatabaseListStore.cacheLocation(for: setup.reference)
        DatabaseListStore.testUpsert(setup.reference)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try setup.original.write(to: cache, options: .atomicProtected)
        let commit = try await replaceAdmittedTarget(reference: setup.reference, token: setup.token,
            context: setup.context, original: setup.original)
        let installed = try Data(contentsOf: XCTUnwrap(LocalDatabaseSaver.resolveLocation(for: setup.reference)).url)
        XCTAssertEqual(FileDigest.sha512(installed), commit.sha512)
        XCTAssertEqual(try Data(contentsOf: cache), setup.original)
        let observations = ScopeObservations()
        var scope = LocalDatabaseSaver.SecurityScopeIO()
        // This observes grant lifetime; a temporary file does not prove a signed sandbox grant.
        scope.begin = { url in
            let depth = observations.begin()
            XCTAssertEqual(FileManager.default.fileExists(atPath: setup.source.fileURL.path), depth == 1,
                "The outer grant must precede retirement and remain open for the nested cache publication")
            XCTAssertEqual(try? PendingLocalSaveStore.targetIdentity(at: url), commit.installedTarget)
            return true
        }
        scope.end = { _ in
            XCTAssertFalse(FileManager.default.fileExists(atPath: setup.source.fileURL.path))
            XCTAssertEqual(try? Data(contentsOf: cache), installed)
            observations.end()
        }
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference, scopeIO: scope), .resolved)
        XCTAssertEqual(observations.events, ["begin:1", "begin:2", "end:2", "end:1"])
        XCTAssertEqual(try Data(contentsOf: cache), installed)
        XCTAssertNil(try PendingLocalSaveStore.recovery(for: setup.reference.id).admission)
    }

    private final class ScopeObservations: @unchecked Sendable {
        private let lock = NSLock()
        private var depth = 0
        private var values: [String] = []
        var events: [String] { lock.lock(); defer { lock.unlock() }; return values }
        func begin() -> Int { lock.lock(); defer { lock.unlock() }; depth += 1; values.append("begin:\(depth)"); return depth }
        func end() { lock.lock(); defer { lock.unlock() }; values.append("end:\(depth)"); depth -= 1 }
    }

    func testConsumeUnlinkThenDirectoryFailureRetainsAdmissionAndLaterSource() async throws {
        let setup = try makeAdmittedSave()
        let commit = try await replaceAdmittedTarget(reference: setup.reference, token: setup.token,
            context: setup.context, original: setup.original)
        let later = try seedAcceptedSource(setup.original, for: setup.reference.id)
        var io = PendingLocalSaveStore.StorageIO()
        io.synchronize = { _ in throw POSIXError(.EIO) }
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference, io: io), .retainedForRecovery)
        let restarted = try PendingLocalSaveStore.recovery(for: setup.reference.id)
        XCTAssertEqual(restarted.admission?.operationID, setup.token.admission.operationID)
        XCTAssertTrue(restarted.needsRecovery)
        XCTAssertEqual(try Data(contentsOf: later.fileURL), setup.original)
    }

    private func ownerRecordURL(for id: UUID) -> URL {
        AppGroupContainer.url.appendingPathComponent("pending-local-save-owners/\(id.uuidString)/owner.json")
    }

    func testInstalledMergeBookmarkKeepsUnconfirmedOrChangedOwnershipSources() throws {
        for change in ["target-inode", "ciphertext", "reference-epoch", "removal", "unconfirmed-target", "bookmark-flush", "new-source"] {
            let url = try makeScratchDatabaseCopy()
            let reference = try DatabaseListStore.add(url: url)
            let original = try Data(contentsOf: url)
            let source = try seedAcceptedSource(original, for: reference.id)
            let sourceReceipt = try PendingLocalSaveStore.read(source).receipt
            let token = try PendingLocalSaveStore.admit([sourceReceipt], for: reference.id,
                target: PendingLocalSaveStore.targetIdentity(at: url), baseline: FileDigest.sha512(original), masterKeyChangedAt: nil)
            var replacement = LocalDatabaseSaver.ReplacementIO()
            if change == "unconfirmed-target" { replacement.synchronize = { _ in throw POSIXError(.EACCES) } }
            let outcome = try LocalDatabaseSaver.replaceFileAtomically(original, at: url,
                expectedSHA512: FileDigest.sha512(original), authorization: .init(databaseID: reference.id, token: token), io: replacement)
            let commit: PendingLocalSaveStore.CommitReceipt
            switch outcome {
            case .replaced(let value), .replacedWithoutConfirmedDurability(let value): commit = try XCTUnwrap(value)
            default: return XCTFail("Expected observed real replacement for \(change)")
            }
            switch change {
            case "target-inode": try original.write(to: url, options: .atomic)
            case "ciphertext":
                let file = try FileHandle(forWritingTo: url)
                try file.write(contentsOf: Data(repeating: 0xA1, count: original.count))
                try file.close()
                XCTAssertEqual(try PendingLocalSaveStore.targetIdentity(at: url), commit.installedTarget)
            case "reference-epoch":
                var changed = reference
                changed.lastMasterKeyChangeAt = .now
                DatabaseListStore.testUpsert(changed)
            case "removal":
                XCTAssertFalse(DatabaseListStore.remove(id: reference.id))
                XCTAssertFalse(PendingLocalSaveStore.isRevoked(reference.id))
            default: break
            }
            var writer = DurableFileWriteIO()
            let publications = PendingEffectCounter()
            if change == "bookmark-flush" {
                writer.afterPublication = { _ in publications.increment(); throw POSIXError(.EIO) }
            }
            if change == "removal" {
                let renewed = try DatabaseListStore.publishInstalledMergeBookmark(for: reference, commit: commit, grantedTarget: url)
                XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: renewed.after), .resolved)
                XCTAssertFalse(FileManager.default.fileExists(atPath: source.fileURL.path))
            } else if change == "new-source" {
                let laterBytes = Data("another encrypted source owned by a later operation".utf8)
                let later = try seedAcceptedSource(laterBytes, for: reference.id)
                let renewed = try DatabaseListStore.publishInstalledMergeBookmark(for: reference, commit: commit, grantedTarget: url)
                XCTAssertEqual(try PendingLocalSaveStore.recovery(for: reference.id).receipts.count, 2,
                    "A bookmark publication alone never consumes sources")
                XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: renewed.after), .resolved)
                XCTAssertFalse(FileManager.default.fileExists(atPath: source.fileURL.path))
                XCTAssertEqual(try Data(contentsOf: later.fileURL), laterBytes)
                XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), laterBytes,
                    "The old merge cannot replace a later source's shared ciphertext")
                assertSavesEqual(PendingLocalSaveStore.saves(for: reference.id), [later])
            } else {
                XCTAssertThrowsError(try DatabaseListStore.publishInstalledMergeBookmark(for: reference,
                    commit: commit, grantedTarget: url, io: writer), change)
                XCTAssertEqual(try Data(contentsOf: source.fileURL), original)
                XCTAssertEqual(try PendingLocalSaveStore.recovery(for: reference.id).admission?.operationID, token.admission.operationID)
                if change == "bookmark-flush" { XCTAssertEqual(publications.count, 1) }
            }
        }
    }

    private func replaceAdmittedTarget(reference: DatabaseReference, token: PendingLocalSaveStore.Token,
        context: SaveContext, original: Data) async throws -> PendingLocalSaveStore.CommitReceipt {
        let draft = context.draft
        let key = context.compositeKey
        return try await Task.detached {
            let live = LocalDatabaseSaver.Environment.live
            let header = try live.extractHeader(original, key, .mainApp)
            let bytes = try live.encryptDraft(draft, key, header, .mainApp).data
            let location = try XCTUnwrap(LocalDatabaseSaver.resolveLocation(for: reference, renewBookmark: false))
            let outcome = try LocalDatabaseSaver.replaceFileAtomically(bytes, at: location.url,
                expectedSHA512: FileDigest.sha512(original), authorization: .init(databaseID: reference.id,
                    token: token, expectedMasterKeyChangeAt: reference.lastMasterKeyChangeAt))
            guard case .replaced(let receipt) = outcome else {
                XCTFail("The real replacement must be confirmed before testing its separate completion boundary")
                throw SaveError.saveContextUnavailable
            }
            return try XCTUnwrap(receipt)
        }.value
    }

    private func makeAdmittedSave(sourceCount: Int = 1) throws -> (reference: DatabaseReference, original: Data,
        source: PendingLocalSaveStore.PendingSave, sources: [PendingLocalSaveStore.PendingSave], token: PendingLocalSaveStore.Token, context: SaveContext) {
        let url = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: url)
        DatabaseListStore.testUpsert(reference)
        let original = try Data(contentsOf: url)
        let sources = try (0..<sourceCount).map { index in
            try seedAcceptedSource(original, for: reference.id, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)))
        }
        let receipts = try PendingLocalSaveStore.recovery(for: reference.id).receipts
        let token = try PendingLocalSaveStore.admit(receipts, for: reference.id,
            target: LocalDatabaseSaver.captureTarget(for: reference), baseline: FileDigest.sha512(original), masterKeyChangedAt: nil)
        return (reference, original, try XCTUnwrap(sources.first), sources, token, try makeDirtySaveContext(data: original, entryTitle: "Merged Output"))
    }

    func testParentAliasDoesNotAuthorizeExportOrDiscardOfTheMovedSource() throws {
        let id = UUID()
        let bytes = Data("exact source".utf8)
        let source = try seedAcceptedSource(bytes, for: id)
        let snapshot = try PendingLocalSaveStore.recovery(for: id)
        let parent = source.fileURL.deletingLastPathComponent()
        let moved = parent.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        XCTAssertThrowsError(try PendingLocalSaveStore.export(XCTUnwrap(snapshot.receipts.first), for: id))
        XCTAssertThrowsError(try PendingLocalSaveStore.discard(snapshot))
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(source.fileURL.lastPathComponent)), bytes)
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: id))
    }

    func testRemovalListWriteFailureKeepsReferenceAndLeavesItWritable() throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        _ = try PendingLocalSaveStore.recovery(for: reference.id)
        let root = AppGroupContainer.url
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: root.path) }
        guard !FileManager.default.isWritableFile(atPath: root.path) else { throw XCTSkip("Host bypasses POSIX write denial") }
        XCTAssertFalse(DatabaseListStore.remove(id: reference.id))
        let list = try JSONDecoder().decode([DatabaseReference].self,
            from: Data(contentsOf: root.appendingPathComponent("database-list.json")))
        XCTAssertTrue(list.contains { $0.id == reference.id })
        XCTAssertFalse(PendingLocalSaveStore.isRevoked(reference.id), "A refused removal left a listed database unwritable")
        let original = try Data(contentsOf: url)
        let written = try LocalDatabaseSaver.replaceFileAtomically(original + Data("late".utf8), at: url,
            expectedSHA512: FileDigest.sha512(original), authorization: .init(databaseID: reference.id))
        guard case .replaced = written else { return XCTFail("\(written)") }
    }

    func testSavesAndRemovalStillWorkWhenTheAppGroupIsDenied() async throws {
        AppGroupContainer.deniesForTesting = true
        defer { AppGroupContainer.deniesForTesting = false }
        XCTAssertNil(AppGroupContainer.resolvedURL)
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let sessionKey = SymmetricKey(size: .bits256)
        var sha = FileDigest.sha512(try Data(contentsOf: url))
        for title in ["First Save", "Second Save"] {
            let parsed = try KDBXParser.parseWithMeta(data: try Data(contentsOf: url), password: fixturePassword, sessionKey: sessionKey)
            var draft = DatabaseDraft(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey)
            draft = try draft.apply(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: draft.rootGroup),
                draft: EntryDraftPayload(title: title, password: "secret")))
            let result = try await LocalDatabaseSaver.save(draft: draft, reference: reference,
                compositeKey: KDBXCrypto.compositeKey(password: fixturePassword), openTimeSHA512: sha)
            guard case .saved(let newSHA, _, _) = result else { return XCTFail("\(title): \(result)") }
            sha = newSHA
        }
        XCTAssertEqual(DatabaseListStore.remove(observed: try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })), .removed)
        XCTAssertFalse(DatabaseListStore.databases.contains { $0.id == reference.id })
    }

    /// False where the test host has no usable Keychain: no entitlement for the access group, or
    /// an authorization failure, which a development-signed Mac host gets from macOS 27.3.
    private func storeCompositeKeyIfKeychainAllows(for databaseID: UUID) throws -> Bool {
        do {
            try KeychainService.storeCompositeKey(SymmetricKey(size: .bits256), for: databaseID)
            return true
        } catch KeychainService.KeychainError.storeFailed(let status)
            where [errSecMissingEntitlement, errSecAuthFailed].contains(status) {
            return false
        }
    }

    func testRemovalRegistryFailureRetainsDataAndSameIDRetryCompletes() async throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let cache = try XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: reference))
        let cached = try Data(contentsOf: cache)
        let hasKeychain = try storeCompositeKeyIfKeychainAllows(for: reference.id)
        defer { KeychainService.deleteCompositeKey(for: reference.id) }
        let noRemoval = expectation(description: "No identity removal before registry publication")
        noRemoval.isInverted = true
        CredentialIdentityStoreManager.removeDatabaseObserver = { id, _ in if id == reference.id { noRemoval.fulfill() } }
        defer { CredentialIdentityStoreManager.removeDatabaseObserver = nil }
        var io = DurableFileWriteIO()
        io.synchronizeFile = { _ in throw POSIXError(.EIO) }
        XCTAssertEqual(DatabaseListStore.remove(observed: reference, io: io), .notPublished)
        // The row stayed listed, so the refused removal leaves the database writable.
        XCTAssertFalse(PendingLocalSaveStore.isRevoked(reference.id))
        XCTAssertTrue(DatabaseListStore.databases.contains { $0.id == reference.id })
        XCTAssertEqual(try Data(contentsOf: cache), cached)
        if hasKeychain { XCTAssertTrue(KeychainService.hasStoredKey(for: reference.id)) }
        let original = try Data(contentsOf: url)
        let written = try LocalDatabaseSaver.replaceFileAtomically(original + Data("late".utf8), at: url,
            expectedSHA512: FileDigest.sha512(original), authorization: .init(databaseID: reference.id))
        guard case .replaced = written else { return XCTFail("\(written)") }
        await fulfillment(of: [noRemoval], timeout: 0.2)
        await CredentialIdentityStoreManager.waitForPendingMutations()
        let removed = expectation(description: "Identity removal after durable registry publication")
        CredentialIdentityStoreManager.removeDatabaseObserver = { id, _ in if id == reference.id { removed.fulfill() } }
        XCTAssertEqual(DatabaseListStore.remove(observed: reference), .removed)
        await fulfillment(of: [removed], timeout: 1)
        await CredentialIdentityStoreManager.waitForPendingMutations()
        XCTAssertFalse(DatabaseListStore.databases.contains { $0.id == reference.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        if hasKeychain { XCTAssertFalse(KeychainService.hasStoredKey(for: reference.id)) }
    }

    func testRemovalVisibleUnconfirmedKeepsCacheAndDoesNotEnqueueCleanup() async throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: url)
        let cache = try XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: reference))
        let bytes = try Data(contentsOf: cache)
        let hasKeychain = try storeCompositeKeyIfKeychainAllows(for: reference.id)
        defer { KeychainService.deleteCompositeKey(for: reference.id); try? FileManager.default.removeItem(at: cache) }
        let noRemoval = expectation(description: "No identity removal after unconfirmed registry publication")
        noRemoval.isInverted = true
        CredentialIdentityStoreManager.removeDatabaseObserver = { id, _ in if id == reference.id { noRemoval.fulfill() } }
        defer { CredentialIdentityStoreManager.removeDatabaseObserver = nil }
        var io = DurableFileWriteIO()
        io.afterPublication = { _ in throw POSIXError(.EIO) }
        XCTAssertEqual(DatabaseListStore.remove(observed: reference, io: io), .visibleUnconfirmed)
        XCTAssertTrue(PendingLocalSaveStore.isRevoked(reference.id))
        XCTAssertEqual(try Data(contentsOf: cache), bytes)
        if hasKeychain { XCTAssertTrue(KeychainService.hasStoredKey(for: reference.id)) }
        XCTAssertEqual(DatabaseListStore.remove(observed: reference), .alreadyMissing)
        XCTAssertEqual(try Data(contentsOf: cache), bytes)
        await fulfillment(of: [noRemoval], timeout: 0.2)
        await CredentialIdentityStoreManager.waitForPendingMutations()
    }

    func testRealStagingFailureReleasesAdmissionForOneExplicitSuccessfulRetry() async throws {
        let url = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: url)
        let original = try Data(contentsOf: url)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "Retry After Proven Failure")) }
        try seedPendingSave(pending, for: reference)
        let attempts = PendingEffectCounter()
        let live = LocalDatabaseSaver.Environment.live
        var environment = live
        environment.replaceFileAtomically = { data, target, baseline, authorization in
            attempts.increment()
            var io = LocalDatabaseSaver.ReplacementIO()
            if attempts.count == 1 {
                io.stage = { bytes, staging in
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                    try writeAtomicallyAndDurably(bytes, to: staging)
                }
            }
            return try LocalDatabaseSaver.replaceFileAtomically(data, at: target, expectedSHA512: baseline, authorization: authorization, io: io)
        }
        let configured = environment
        let vm = DatabaseViewModel(databaseReference: reference, localSaveOperation: { draft, ref, key, hash, reconciled, newKey, settings in
            try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: hash, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: configured)
        })
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertNil(try PendingLocalSaveStore.recovery(for: reference.id).admission)
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
        _ = await vm.mergePendingLocalSaves()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertTrue(try entryTitles(in: Data(contentsOf: url)).contains("Retry After Proven Failure"))
        vm.lock()
    }

    func testTargetChangedAfterDurableReplacePreventsReceiptConsumption() async throws {
        let setup = try makeAdmittedSave()
        let commit = try await replaceAdmittedTarget(reference: setup.reference, token: setup.token,
            context: setup.context, original: setup.original)
        let target = try XCTUnwrap(DatabaseListStore.resolveDatabaseURL(for: setup.reference))
        try setup.original.write(to: target, options: .atomic)
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference), .retainedForRecovery)
        XCTAssertEqual(try Data(contentsOf: setup.source.fileURL), setup.original)
        XCTAssertTrue(try PendingLocalSaveStore.recovery(for: setup.reference.id).needsRecovery)
    }

    func testPartialMultiSourceRetirementPreservesUnconsumedReceiptsAndAdmission() async throws {
        let setup = try makeAdmittedSave(sourceCount: 2)
        let commit = try await replaceAdmittedTarget(reference: setup.reference, token: setup.token,
            context: setup.context, original: setup.original)
        let payloadRemovals = PendingEffectCounter()
        var io = PendingLocalSaveStore.StorageIO()
        io.remove = { url in
            if url.pathExtension == "kdbx" {
                payloadRemovals.increment()
                if payloadRemovals.count == 2 { throw POSIXError(.EIO) }
            }
            try FileManager.default.removeItem(at: url)
        }
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference, io: io), .retainedForRecovery)
        let admitted = setup.token.admission.sources
        let sourceDirectory = AppGroupContainer.url.appendingPathComponent("pending-local-saves/\(setup.reference.id.uuidString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDirectory.appendingPathComponent(admitted[0].relativePath).path))
        XCTAssertEqual(try Data(contentsOf: sourceDirectory.appendingPathComponent(admitted[1].relativePath)), setup.original)
        let restarted = try PendingLocalSaveStore.recovery(for: setup.reference.id)
        XCTAssertEqual(restarted.admission?.operationID, setup.token.admission.operationID)
        XCTAssertTrue(restarted.needsRecovery)
        XCTAssertEqual(restarted.admission?.sources.count, 2)
    }

    func testOldCompletionCannotClearANewerAdmissionWithDifferentCapturedSources() async throws {
        let setup = try makeAdmittedSave()
        let commit = try await replaceAdmittedTarget(reference: setup.reference, token: setup.token,
            context: setup.context, original: setup.original)
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference), .resolved)
        let later = try seedAcceptedSource(setup.original, for: setup.reference.id)
        let captured = try XCTUnwrap(PendingLocalSaveStore.recovery(for: setup.reference.id).receipts.first)
        let next = try PendingLocalSaveStore.admit([captured], for: setup.reference.id,
            target: LocalDatabaseSaver.captureTarget(for: setup.reference), baseline: commit.sha512, masterKeyChangedAt: nil)
        XCTAssertEqual(LocalDatabaseSaver.completePendingMerge(commit, reference: setup.reference), .retainedForRecovery)
        XCTAssertEqual(try PendingLocalSaveStore.recovery(for: setup.reference.id).admission?.operationID, next.admission.operationID)
        XCTAssertEqual(try Data(contentsOf: later.fileURL), setup.original)
    }

    // MARK: - Store

    func testAddKeepsEncryptedBytesUnderTheGroupContainerOldestFirst() throws {
        let databaseID = UUID()
        let earlier = Date(timeIntervalSince1970: 1_800_000_000)

        let second = try seedAcceptedSource(Data("second".utf8), for: databaseID, now: earlier.addingTimeInterval(60))
        let first = try seedAcceptedSource(Data("first".utf8), for: databaseID, now: earlier)

        assertSavesEqual(PendingLocalSaveStore.saves(for: databaseID), [first, second])
        XCTAssertEqual(try Data(contentsOf: first.fileURL), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: second.fileURL), Data("second".utf8))
        XCTAssertTrue(PendingLocalSaveStore.saves(for: UUID()).isEmpty)

        let containerPath = normalizedPath(AppGroupContainer.url)
        for save in [first, second] {
            XCTAssertTrue(normalizedPath(save.fileURL).hasPrefix(containerPath))
            XCTAssertEqual(save.fileURL.pathExtension, "kdbx", "Only .kdbx payloads may be written to the group container")
        }
    }

    func testAddNeverReplacesASaveMadeAtTheSameInstant() throws {
        let databaseID = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let first = try seedAcceptedSource(Data("first".utf8), for: databaseID, now: now)
        let second = try seedAcceptedSource(Data("second".utf8), for: databaseID, now: now)

        XCTAssertNotEqual(first.fileURL, second.fileURL)
        assertSavesEqual(PendingLocalSaveStore.saves(for: databaseID), [first, second])
        XCTAssertEqual(try Data(contentsOf: first.fileURL), Data("first".utf8))
    }

    func testReferenceRemovalRequiresSnapshotDiscardAndKeepsOtherDatabasesSources() throws {
        let reference = try DatabaseListStore.add(url: makeScratchDatabaseCopy())
        let kept = UUID()
        try seedAcceptedSource(Data("removed".utf8), for: reference.id)
        try seedAcceptedSource(Data("kept".utf8), for: kept)

        XCTAssertFalse(DatabaseListStore.remove(id: reference.id))
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
        try PendingLocalSaveStore.discard(PendingLocalSaveStore.recovery(for: reference.id))
        XCTAssertTrue(DatabaseListStore.remove(id: reference.id))

        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: kept))
    }

    func testMoveToBackupsListsTheSaveAmongTheDatabaseBackups() throws {
        let reference = try TestDatabaseSupport.makeReference(for: makeScratchDatabaseCopy())
        let save = try seedAcceptedSource(Data("unmergeable".utf8), for: reference.id)

        let backupURL = try PendingLocalSaveStore.moveToBackups(save, for: reference)

        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertEqual(
            DatabaseListStore.recentBackups(for: reference).map(\.lastPathComponent),
            [backupURL.lastPathComponent]
        )
        XCTAssertEqual(try Data(contentsOf: backupURL), Data("unmergeable".utf8))
        XCTAssertTrue(DatabaseListStore.isRetainedBackup(backupURL))
        XCTAssertEqual(
            DatabaseExportService.backupDate(fromFilename: backupURL.lastPathComponent),
            DatabaseExportService.backupDate(fromFilename: save.fileURL.lastPathComponent),
            "Database Details dates a backup from its filename, and this one keeps the time of the AutoFill save"
        )
    }

    func testBackupRotationNeverRemovesASaveMovedToTheBackups() throws {
        let reference = try TestDatabaseSupport.makeReference(for: makeScratchDatabaseCopy())
        let earlier = Date(timeIntervalSince1970: 1_800_000_000)
        let save = try seedAcceptedSource(Data("unmergeable".utf8), for: reference.id, now: earlier)
        let retainedURL = try PendingLocalSaveStore.moveToBackups(save, for: reference)
        let backupDirectory = DatabaseListStore.databaseBackupDirectoryURL(for: reference)
        for offset in 1...7 {
            let name = LocalDatabaseSaver.backupFilename(for: earlier.addingTimeInterval(Double(offset) * 60))
            try Data("ordinary-\(offset)".utf8).write(to: backupDirectory.appendingPathComponent(name))
        }

        try DatabaseListStore.pruneBackups(for: reference, keeping: 5)

        let remaining = DatabaseListStore.recentBackups(for: reference)
        XCTAssertEqual(remaining.filter { DatabaseListStore.isRetainedBackup($0) == false }.count, 5)
        XCTAssertEqual(try Data(contentsOf: retainedURL), Data("unmergeable".utf8), "The oldest file, and the only copy of the save")

        try DatabaseListStore.pruneBackups(for: reference, keeping: 0)

        XCTAssertEqual(DatabaseListStore.recentBackups(for: reference).map(\.lastPathComponent), [retainedURL.lastPathComponent])
    }

    // MARK: - Saving to the shared copy

    /// The reported failure and its fix in one place: the Mac extension's
    /// sandbox denies the read of the bookmarked file, which is where the save
    /// used to go.
    func testSaveToTheSharedCopySucceedsWhereTheBookmarkedFileCannotBeOpened() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        try DatabaseListStore.cacheDatabaseCopy(original, for: reference)
        let context = try makeDirtySaveContext(data: original, entryTitle: "New Passkey")

        var sandboxed = LocalDatabaseSaver.Environment.live
        let liveRead = sandboxed.readData
        let cachePath = normalizedPath(DatabaseListStore.cacheLocation(for: reference))
        sandboxed.readData = { url in
            guard normalizedPath(url) == cachePath else {
                throw CocoaError(.fileReadNoPermission)
            }
            return try liveRead(url)
        }

        do {
            _ = try await LocalDatabaseSaver.save(
                draft: context.draft,
                reference: reference,
                compositeKey: context.compositeKey,
                openTimeSHA512: context.openTimeSHA512,
                environment: sandboxed
            )
            XCTFail("A save aimed at the bookmarked file cannot succeed without access to it")
        } catch {
            let failure = try XCTUnwrap(error as? LocalSaveBeforeReplacementFailure)
            XCTAssertEqual((failure.underlying as? CocoaError)?.code, .fileReadNoPermission)
        }
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))

        sandboxed.resolveLocation = { LocalDatabaseSaver.sharedCopyLocation(for: $0) }
        let result = try await LocalDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            environment: sandboxed
        )

        guard case .saved(let newSHA512, _, _) = result else {
            return XCTFail("Expected the save to the shared copy to succeed")
        }
        let sharedCopy = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        XCTAssertEqual(FileDigest.sha512(sharedCopy), newSHA512)
        XCTAssertTrue(try entryTitles(in: sharedCopy).contains("New Passkey"))
        XCTAssertEqual(try Data(contentsOf: databaseURL), original, "The bookmarked file is the app's to write")

        let pendingSaves = PendingLocalSaveStore.saves(for: reference.id)
        XCTAssertEqual(pendingSaves.count, 1)
        XCTAssertEqual(try pendingSaves.first.map { try Data(contentsOf: $0.fileURL) }, sharedCopy)

        let backups = DatabaseListStore.recentBackups(for: reference)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try backups.first.map { try Data(contentsOf: $0) }, original)
    }

    func testRealSharedCopyStagingFailureKeepsProvisionalCiphertextOutOfAutomaticMerge() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        try DatabaseListStore.cacheDatabaseCopy(original, for: reference)
        let context = try makeDirtySaveContext(data: original, entryTitle: "Never Saved")

        var environment = LocalDatabaseSaver.Environment.live
        environment.resolveLocation = { LocalDatabaseSaver.sharedCopyLocation(for: $0) }
        environment.replaceFileAtomically = { data, url, baseline, authorization in
            var io = LocalDatabaseSaver.ReplacementIO()
            io.stage = { bytes, staging in
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
                try writeAtomicallyAndDurably(bytes, to: staging)
            }
            return try LocalDatabaseSaver.replaceFileAtomically(data, at: url, expectedSHA512: baseline, authorization: authorization, io: io)
        }

        do {
            _ = try await LocalDatabaseSaver.save(
                draft: context.draft,
                reference: reference,
                compositeKey: context.compositeKey,
                openTimeSHA512: context.openTimeSHA512,
                environment: environment
            )
            XCTFail("Expected the save to fail when the replace step throws")
        } catch {
            XCTAssertNotNil(error as? LocalSaveBeforeReplacementFailure)
        }

        XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertTrue(PendingLocalSaveStore.saves(for: reference.id).isEmpty)
        let recovery = try PendingLocalSaveStore.recovery(for: reference.id)
        XCTAssertTrue(recovery.needsRecovery)
        let retained = try PendingLocalSaveStore.export(XCTUnwrap(recovery.receipts.first), for: reference.id)
        XCTAssertTrue(try entryTitles(in: retained).contains("Never Saved"))
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), original)
    }

    func testSaveAgainstAChangedSharedCopyConflictsAndKeepsNoPendingSave() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let refreshed = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "App Refresh")) }
        try writeAtomicallyAndDurably(refreshed, to: DatabaseListStore.cacheLocation(for: reference), directoryAnchor: AppGroupContainer.url)
        let context = try makeDirtySaveContext(data: original, entryTitle: "Stale Save")

        var environment = LocalDatabaseSaver.Environment.live
        environment.resolveLocation = { LocalDatabaseSaver.sharedCopyLocation(for: $0) }

        let result = try await LocalDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            environment: environment
        )

        guard case .conflict = result else {
            return XCTFail("The shared copy changed after it was read, so the save must conflict")
        }
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), refreshed)
    }

    func testAnAppSaveLeavesTheSharedCopyAloneWhileASaveIsPending() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)
        let context = try makeDirtySaveContext(data: original, entryTitle: "App Edit")

        let result = try await LocalDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512
        )

        guard case .saved = result else {
            return XCTFail("Expected the app save to succeed")
        }
        XCTAssertTrue(try entryTitles(in: try Data(contentsOf: databaseURL)).contains("App Edit"))
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)),
            pending,
            "AutoFill reads the shared copy, and the saved bytes do not hold the pending passkey"
        )
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1)
    }

    func testFailedCacheRefreshDoesNotDeleteAPendingAutoFillSave() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)
        let context = try makeDirtySaveContext(data: original, entryTitle: "App Edit")
        var environment = LocalDatabaseSaver.Environment.live
        environment.cacheDatabaseCopy = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }

        let result = try await LocalDatabaseSaver.save(
            draft: context.draft,
            reference: reference,
            compositeKey: context.compositeKey,
            openTimeSHA512: context.openTimeSHA512,
            environment: environment
        )

        guard case .saved = result else {
            return XCTFail("Expected the app save to succeed")
        }
        XCTAssertTrue(try entryTitles(in: try Data(contentsOf: databaseURL)).contains("App Edit"))
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), pending)
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1)
    }

    func testAutoFillSaveOfABookmarkedDatabaseLandsWhereTheExtensionCanWrite() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        DatabaseListStore.testUpsert(reference)
        let original = try Data(contentsOf: databaseURL)
        try DatabaseListStore.cacheDatabaseCopy(original, for: reference)
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMeta(data: original, password: fixturePassword, sessionKey: sessionKey)
        var environment = AutoFillSaveCoordinator.Environment.live
        environment.populateCredentialStore = { _, _ in }

        let result = try await AutoFillSaveCoordinator.saveNewEntry(
            draftPayload: EntryDraftPayload(title: "example.com", username: "alice", url: "https://example.com"),
            reference: reference,
            rootGroup: parsed.rootGroup,
            meta: parsed.meta,
            sessionKey: sessionKey,
            compositeKey: KDBXCrypto.compositeKey(password: fixturePassword),
            openTimeSHA512: FileDigest.sha512(original),
            environment: environment
        )

        guard case .saved(let outcome) = result else {
            return XCTFail("Expected the AutoFill save to succeed")
        }
        let sharedCopy = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        XCTAssertEqual(FileDigest.sha512(sharedCopy), outcome.newSHA512)
        #if os(macOS)
        XCTAssertTrue(LocalDatabaseSaver.autoFillSavesAwaitWriteBack(for: reference))
        XCTAssertEqual(try Data(contentsOf: databaseURL), original, "The Mac extension cannot open the bookmarked file")
        XCTAssertEqual(
            try PendingLocalSaveStore.saves(for: reference.id).map { try Data(contentsOf: $0.fileURL) },
            [sharedCopy]
        )
        #else
        XCTAssertFalse(LocalDatabaseSaver.autoFillSavesAwaitWriteBack(for: reference))
        XCTAssertEqual(try Data(contentsOf: databaseURL), sharedCopy, "The iOS extension writes the bookmarked file itself")
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        #endif
    }

    #if os(macOS)
    func testOnlyBookmarkedLocalDatabasesAwaitWriteBackOnTheMac() throws {
        let bookmarked = try TestDatabaseSupport.makeReference(for: makeScratchDatabaseCopy())
        var appOnly = bookmarked
        appOnly.bookmarkData = nil

        XCTAssertTrue(LocalDatabaseSaver.autoFillSavesAwaitWriteBack(for: bookmarked))
        XCTAssertFalse(
            LocalDatabaseSaver.autoFillSavesAwaitWriteBack(for: appOnly),
            "A database without a bookmark lives in the shared copy, which is its only file"
        )
        XCTAssertFalse(LocalDatabaseSaver.autoFillSavesAwaitWriteBack(for: makeCloudReference()))

        let location = try XCTUnwrap(LocalDatabaseSaver.Environment.autoFillExtension.resolveLocation(bookmarked))
        XCTAssertEqual(normalizedPath(location.url), normalizedPath(DatabaseListStore.cacheLocation(for: bookmarked)))
        XCTAssertTrue(location.awaitsWriteBack)
        XCTAssertFalse(location.usesSecurityScope)
    }
    #endif

    // MARK: - Merging into the database file

    func testUnlockMergesAPendingSaveIntoTheDatabaseFileAndRemovesIt() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.state, .unlocked)
        let saved = try Data(contentsOf: databaseURL)
        XCTAssertTrue(try entryTitles(in: saved).contains("New Passkey"))
        XCTAssertTrue(Set(try entryTitles(in: saved)).isSuperset(of: try entryTitles(in: original)))
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertEqual(vm.openTimeSHA512, FileDigest.sha512(saved))
        XCTAssertTrue(allEntryTitles(in: try XCTUnwrap(vm.rootGroup)).contains("New Passkey"))
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), saved)
        XCTAssertTrue(
            try DatabaseListStore.recentBackups(for: reference).contains { try Data(contentsOf: $0) == original },
            "The file's previous bytes are backed up like any other save"
        )
        XCTAssertNil(vm.pendingUploadMergeFailure)
        XCTAssertNil(vm.saveError)
        XCTAssertFalse(vm.isSaving)
    }

    func testUnlockKeepsWhatTheFileGainedSinceTheSharedCopyWasTaken() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        let changedElsewhere = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "Added In Another App")) }
        try changedElsewhere.write(to: databaseURL, options: .atomic)
        try seedPendingSave(pending, for: reference)
        try seedAcceptedSource(pending, for: reference.id)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        let titles = try entryTitles(in: try Data(contentsOf: databaseURL))
        XCTAssertTrue(titles.contains("New Passkey"))
        XCTAssertTrue(titles.contains("Added In Another App"))
        XCTAssertEqual(titles.filter { $0 == "New Passkey" }.count, 1, "Merging the same save twice adds it once")
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
    }

    /// AutoFill added a passkey to a shared copy older than the file: the file's later edit stays.
    func testUnlockAddsAPendingPasskeyToTheEntryTheFileHasSinceChanged() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let id = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func edit(_ group: KPGroup, after seconds: TimeInterval, _ change: (inout KPEntry) -> Void) {
            guard let index = group.entries.firstIndex(where: { $0.id == id }) else { return XCTFail("Missing entry") }
            var entry = group.entries[index]
            entry.history.append(entry.cloneForHistory())
            change(&entry)
            entry.lastModificationTime = base.addingTimeInterval(seconds)
            group.entries[index] = entry
        }
        let original = try makeVariantData(of: Data(contentsOf: databaseURL)) {
            $0.entries.append(KPEntry(id: id, title: "Login", username: "old", lastModificationTime: base))
        }
        let changedElsewhere = try makeVariantData(of: original) {
            edit($0, after: 60) { $0.username = "new" }
        }
        let pending = try makeVariantData(of: original) {
            edit($0, after: 120) {
                $0.customFields[PasskeyCredential.relyingPartyKey] = "example.com"
                $0.customFields[PasskeyCredential.privateKeyPEMKey] = "PEM"
            }
        }
        try changedElsewhere.write(to: databaseURL, options: .atomic)
        try seedPendingSave(pending, for: reference)
        try seedAcceptedSource(pending, for: reference.id)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        let root = try KDBXParser.parse(
            data: Data(contentsOf: databaseURL), password: fixturePassword, sessionKey: SymmetricKey(size: .bits256)
        )
        let saved = try XCTUnwrap(root.allEntries.first { $0.id == id })
        XCTAssertEqual(saved.username, "new")
        XCTAssertEqual(saved.customFields[PasskeyCredential.relyingPartyKey], "example.com")
        XCTAssertNotNil(saved.passkeyPrivateKey)
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
    }

    func testUnlockLeavesTheSharedCopyAloneWhileASaveIsPending() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        var reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        reference.isReadOnly = true
        let original = try Data(contentsOf: databaseURL)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(vm.state, .unlocked)
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)),
            pending,
            "Replacing the shared copy from the file would hide the save from AutoFill"
        )
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1, "A read-only session cannot merge")
        XCTAssertEqual(try Data(contentsOf: databaseURL), original)
    }

    func testUnlockWithoutAPendingSaveStillRefreshesTheSharedCopy() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        DatabaseListStore.testUpsert(reference)
        try writeAtomicallyAndDurably(Data("stale".utf8), to: DatabaseListStore.cacheLocation(for: reference), directoryAnchor: AppGroupContainer.url)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), original)
        XCTAssertEqual(try Data(contentsOf: databaseURL), original)
    }

    func testAPendingSaveThatCannotBeOpenedMovesToTheBackupsAndIsReported() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let unreadable = Data("not-a-kdbx-file".utf8)
        try seedPendingSave(unreadable, for: reference)
        let vm = DatabaseViewModel(databaseReference: reference)

        await vm.unlock(password: fixturePassword)

        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        let backupURL = try XCTUnwrap(
            DatabaseListStore.recentBackups(for: reference).first { (try? Data(contentsOf: $0)) == unreadable }
        )
        guard case .changeUnreadable(.backup(let reportedURL))? = vm.pendingUploadMergeFailure else {
            return XCTFail("Expected the unreadable save to be reported, got \(String(describing: vm.pendingUploadMergeFailure))")
        }
        XCTAssertEqual(normalizedPath(reportedURL), normalizedPath(backupURL))
        XCTAssertEqual(try Data(contentsOf: databaseURL), original)
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)),
            original,
            "The shared copy follows the file again"
        )
    }

    func testMovedMergeOwnBookmarkRefreshesTailCacheAfterDivergedBackup() async throws {
        try await exerciseOwnMergeBookmarkTail(fault: nil)
    }

    func testMergeTailCannotUseOwnBookmarkForChangedOrUnprovenAuthority() async throws {
        for fault in ["new-source", "provisional", "foreign-reference", "epoch", "removal", "missing-receipt", "foreign-receipt", "unconfirmed"] {
            try await exerciseOwnMergeBookmarkTail(fault: fault)
        }
    }

    func testOwnMergeTailReferenceCannotPublishAfterActualSettledRekey() async throws {
        try await exerciseOwnMergeBookmarkTail(fault: "settled-rekey")
    }

    private func exerciseOwnMergeBookmarkTail(fault: String?) async throws {
        let old = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: old)
        let original = try Data(contentsOf: old)
        let moved = old.deletingLastPathComponent().appendingPathComponent("moved-tail-\(UUID().uuidString).kdbx")
        try FileManager.default.moveItem(at: old, to: moved)
        let diverged = try makeVariantData(of: original,
            binaryPoolFields: [Data([0]) + Data("diverged-attachment".utf8)]) { root in
                var entry = KPEntry(title: "Diverged Tail Source")
                entry.attachments = [KPAttachment(name: "note.txt", ref: 0)]
                root.entries.append(entry)
            }
        let mergeable = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "Tail Passkey")) }
        try seedPendingSave(diverged, for: reference, now: Date(timeIntervalSince1970: 1_800_000_000))
        _ = try seedAcceptedSource(mergeable, for: reference.id, now: Date(timeIntervalSince1970: 1_800_000_060))
        let oldCache = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        let observations = TailMergeObservations()
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let live = LocalDatabaseSaver.Environment.live
        let vm = DatabaseViewModel(databaseReference: reference, localDatabaseReadOperation: { ref in
            let read = try await DatabaseViewModel.readLocalDatabase(reference: ref, resolveBookmark: { _ in (moved, true) })
            XCTAssertNil(read.bookmarkRenewal, "Existing sources must defer the initial renewal")
            return read
        }, localPublicationFailure: { trace.record($0, $1) }, localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
            var environment = live
            environment.resolveLocation = { _ in .init(url: moved, usesSecurityScope: false, awaitsWriteBack: false) }
            environment.localPublicationFailure = { trace.record($0, $1) }
            if fault == "unconfirmed" {
                environment.replaceFileAtomically = { bytes, target, baseline, authorization in
                    var io = LocalDatabaseSaver.ReplacementIO()
                    io.synchronize = { _ in throw POSIXError(.EIO) }
                    return try LocalDatabaseSaver.replaceFileAtomically(bytes, at: target, expectedSHA512: baseline,
                        authorization: authorization, io: io)
                }
            }
            let result = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
            if newKey != nil || settings != nil { return result }
            guard case .saved(let outputSHA, let express, let receipt) = result else { return result }
            let commit = try XCTUnwrap(receipt)
            let renewal = try XCTUnwrap(commit.mergeCompletion?.bookmark)
            XCTAssertEqual(renewal.before.bookmarkData, reference.bookmarkData)
            XCTAssertNotEqual(renewal.before.bookmarkData, renewal.after.bookmarkData,
                "Moved pathname plus real replacement must produce the deterministic R0/R1 distinction")
            XCTAssertEqual(commit.mergeCompletion?.resolution, .resolved)
            XCTAssertEqual(commit.installedTarget, renewal.target)
            observations.record(renewal)
            switch fault {
            case "new-source":
                let cache = DatabaseListStore.cacheLocation(for: ref)
                let prepared = try PendingLocalSaveStore.prepareSource(mergeable, for: ref.id,
                    baseCacheSHA512: FileDigest.sha512(Data(contentsOf: cache)))
                try writeAtomicallyAndDurably(mergeable, to: cache, directoryAnchor: AppGroupContainer.url)
                guard PendingLocalSaveStore.activateSource(prepared) == .accepted else {
                    throw PendingLocalSaveStore.OwnershipError.recoveryRequired
                }
            case "provisional":
                _ = try PendingLocalSaveStore.prepareSource(mergeable, for: reference.id,
                    baseCacheSHA512: FileDigest.sha512(Data(contentsOf: DatabaseListStore.cacheLocation(for: ref))))
            case "foreign-reference":
                let other = try SecurityScopedBookmarkManager.makeBookmarkData(for: old.deletingLastPathComponent())
                var changed = renewal.after
                changed.bookmarkData = other
                DatabaseListStore.testUpsert(changed)
            case "epoch":
                var changed = renewal.after
                changed.lastMasterKeyChangeAt = Date(timeIntervalSince1970: 2_000_000_000)
                DatabaseListStore.testUpsert(changed)
            case "removal":
                XCTAssertFalse(DatabaseListStore.remove(id: ref.id), "Unarchived source prevents deletion")
                XCTAssertFalse(PendingLocalSaveStore.isRevoked(ref.id))
            case "missing-receipt": return .saved(newSHA512: outputSHA, expressKey: express)
            case "foreign-receipt":
                var foreign = PendingLocalSaveStore.CommitReceipt(databaseID: UUID(), admission: commit.admission,
                    sha512: commit.sha512, operationID: commit.operationID)
                foreign.targetCommit = commit.targetCommit
                foreign.encryptedSnapshot = commit.encryptedSnapshot
                foreign.mergeCompletion = commit.mergeCompletion
                return .saved(newSHA512: outputSHA, expressKey: express, localCommit: foreign)
            default: break
            }
            return result
        }, localReadKeyPersistOperation: { _, _, _ in false }, expressUnlockKeySaveOperation: { _, _ in },
            storedKeyPresenceCheck: { _ in false }, storedKeyStoreOperation: { _, _ in })
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        let installed = try Data(contentsOf: moved)
        XCTAssertTrue(try entryTitles(in: installed).contains("Tail Passkey"), "\(fault ?? "positive"): " + trace.summary)
        let cache = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        if fault == nil || fault == "settled-rekey" || fault == "removal" {
            let renewal = try XCTUnwrap(observations.renewal)
            XCTAssertEqual(vm.databaseReference.bookmarkData, renewal.after.bookmarkData)
            XCTAssertEqual(cache, installed, trace.summary)
            XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        } else if fault == "new-source" {
            XCTAssertEqual(cache, mergeable, "A later accepted source owns the cache")
            XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
        } else {
            XCTAssertEqual(cache, oldCache, "Rejected or incomplete tail must not overwrite retained ciphertext: \(fault ?? "")")
        }
        if fault == "unconfirmed" || fault == "missing-receipt" {
            let retained = try PendingLocalSaveStore.recovery(for: reference.id)
            if fault == "missing-receipt" {
                XCTAssertEqual(vm.pendingUploadMergeFailure, .localSaveBookkeeping)
                XCTAssertTrue(PendingLocalSaveStore.hasSaves(for: reference.id))
            } else { XCTAssertTrue(retained.needsRecovery || retained.isRevoked) }
            XCTAssertTrue(retained.receipts.contains(where: { (try? PendingLocalSaveStore.export($0, for: reference.id)) == diverged }))
        } else if fault != "removal" {
            let backup = try XCTUnwrap(DatabaseListStore.recentBackups(for: reference).first { (try? Data(contentsOf: $0)) == diverged })
            XCTAssertEqual(try Data(contentsOf: backup), diverged)
            guard case .attachmentsDivergedFromFile(let reported)? = vm.pendingUploadMergeFailure else {
                return XCTFail("Exact divergent backup must remain actionable: \(fault ?? "positive") " + trace.summary)
            }
            XCTAssertEqualFilePaths(reported, backup)
        }
        if fault == "settled-rekey" {
            let tailReference = vm.databaseReference
            let lease = try PendingLocalSaveStore.captureCacheReadLease(for: tailReference)
            try await vm.changeMasterKey(newPassword: "tail epoch B", newKeyFileData: nil,
                newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
            let rekeyed = try Data(contentsOf: moved)
            _ = try KDBXParser.parse(data: rekeyed, password: "tail epoch B", sessionKey: SymmetricKey(size: .bits256))
            XCTAssertThrowsError(try LocalDatabaseSaver.cacheLocalSnapshot(installed, for: tailReference, lease: lease))
            XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), rekeyed)
            XCTAssertEqual(try Data(contentsOf: moved), rekeyed)
        }
    }

    private final class TailMergeObservations: @unchecked Sendable {
        private let lock = NSLock()
        private var value: DatabaseListStore.DatabaseBookmarkRenewal?
        var renewal: DatabaseListStore.DatabaseBookmarkRenewal? { lock.withLock { value } }
        func record(_ renewal: DatabaseListStore.DatabaseBookmarkRenewal) { lock.withLock { value = renewal } }
    }

    func testAPendingSaveWithDivergedAttachmentsMovesToTheBackupsAndIsReported() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let diverged = try makeVariantData(
            of: original,
            binaryPoolFields: [Data([0x00]) + Data("attachment-bytes".utf8)]
        ) { visibleRoot in
            var entry = KPEntry(title: "Entry With Attachment")
            entry.attachments = [KPAttachment(name: "note.txt", ref: 0)]
            visibleRoot.entries.append(entry)
        }
        let mergeable = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(diverged, for: reference, now: Date(timeIntervalSince1970: 1_800_000_000))
        try seedAcceptedSource(mergeable, for: reference.id, now: Date(timeIntervalSince1970: 1_800_000_060))
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let vm = diagnosticViewModel(reference, trace: trace)
        defer { vm.lock() }

        await vm.unlock(password: fixturePassword)

        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        let backupURL = try XCTUnwrap(
            DatabaseListStore.recentBackups(for: reference).first { (try? Data(contentsOf: $0)) == diverged }
        )
        guard case .attachmentsDivergedFromFile(let reportedURL)? = vm.pendingUploadMergeFailure else {
            return XCTFail("Expected the diverged save to be reported, got \(String(describing: vm.pendingUploadMergeFailure))")
        }
        XCTAssertEqual(normalizedPath(reportedURL), normalizedPath(backupURL))
        let titles = try entryTitles(in: try Data(contentsOf: databaseURL))
        XCTAssertTrue(titles.contains("New Passkey"), "One unmergeable save must not hold back the others")
        XCTAssertFalse(titles.contains("Entry With Attachment"))
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)),
            try Data(contentsOf: databaseURL),
            "diverged-cache-byte-comparison boundaries=" + trace.summary
        )
    }

    func testASaveMovedToTheBackupsSurvivesTheBackupRotationOfLaterSaves() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let diverged = try makeVariantData(
            of: original,
            binaryPoolFields: [Data([0x00]) + Data("attachment-bytes".utf8)]
        ) { visibleRoot in
            var entry = KPEntry(title: "Only Copy Of This Passkey")
            entry.attachments = [KPAttachment(name: "note.txt", ref: 0)]
            visibleRoot.entries.append(entry)
        }
        try seedPendingSave(diverged, for: reference)
        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        let retainedURL = try XCTUnwrap(
            DatabaseListStore.recentBackups(for: reference).first { (try? Data(contentsOf: $0)) == diverged }
        )

        for index in 1...6 {
            vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Later Edit \(index)")
            try await vm.save()
        }

        XCTAssertEqual(
            try entryTitles(in: try Data(contentsOf: databaseURL)).filter { $0.hasPrefix("Later Edit") }.count,
            6
        )
        let backups = DatabaseListStore.recentBackups(for: reference)
        XCTAssertEqual(backups.filter { DatabaseListStore.isRetainedBackup($0) == false }.count, 5, "Ordinary backups still rotate")
        XCTAssertEqual(try Data(contentsOf: retainedURL), diverged)
        XCTAssertTrue(try entryTitles(in: try Data(contentsOf: retainedURL)).contains("Only Copy Of This Passkey"))
    }

    func testAPendingSaveWaitsForUnsavedEditsAndIsMergedByTheSaveThatWritesThem() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let vm = DatabaseViewModel(databaseReference: reference)
        await vm.unlock(password: fixturePassword)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)
        vm.draft = try makeDirtyDraft(from: vm, entryTitle: "Unsaved Edit")

        await vm.mergePendingLocalSaves()

        XCTAssertEqual(try Data(contentsOf: databaseURL), original, "Unsaved edits are the user's to save or discard")
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1)
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), pending)

        try await vm.save()

        let saved = try Data(contentsOf: databaseURL)
        let titles = try entryTitles(in: saved)
        XCTAssertTrue(titles.contains("Unsaved Edit"))
        XCTAssertTrue(titles.contains("New Passkey"), "The save the merge was waiting for must run it")
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)),
            saved,
            "AutoFill must never lose sight of the passkey"
        )
        XCTAssertTrue(allEntryTitles(in: try XCTUnwrap(vm.rootGroup)).contains("New Passkey"))
        XCTAssertNil(vm.draft)
    }

    func testChangingTheMasterKeyMergesAPendingSaveFirst() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        DatabaseListStore.testUpsert(reference)
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let vm = diagnosticViewModel(reference, trace: trace)
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: vm.databaseReference)

        do {
            try await vm.changeMasterKey(
                newPassword: "rotated-master",
                newKeyFileData: nil,
                newKeyFileBookmarkData: nil,
                newKeyFileFilename: nil
            )
        } catch {
            XCTFail(trace.failure(error, at: "pending-rekey"))
            throw error
        }

        let rekeyed = try Data(contentsOf: databaseURL)
        let reopened = try KDBXParser.parse(data: rekeyed, password: "rotated-master", sessionKey: SymmetricKey(size: .bits256))
        XCTAssertTrue(
            allEntryTitles(in: reopened).contains("New Passkey"),
            "A save written under the old key cannot be merged once the key has changed"
        )
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), rekeyed)
    }

    func testChangingTheMasterKeyIsRefusedWhileAPendingSaveCannotBeMerged() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        DatabaseListStore.testUpsert(reference)
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let vm = diagnosticViewModel(reference, trace: trace)
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: vm.databaseReference)
        let changedElsewhere = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "Added In Another App")) }
        try changedElsewhere.write(to: databaseURL, options: .atomic)

        do {
            try await vm.changeMasterKey(
                newPassword: "rotated-master",
                newKeyFileData: nil,
                newKeyFileBookmarkData: nil,
                newKeyFileFilename: nil
            )
            XCTFail("The pending save is still under the old key")
        } catch {
            // Not `pendingUploadsExist`: its message tells the user to wait
            // for the upload, and no amount of waiting moves this session's
            // baseline past the change another app made.
            XCTAssertEqual(error as? DatabaseViewModel.RekeyError, .conflict, trace.failure(error, at: "pending-conflict-rekey"))
            XCTAssertEqual(
                MasterKeyChangeViewModel.message(for: error),
                String(localized: "The database file changed since it was opened. Reload the database and try again.")
            )
        }

        XCTAssertEqual(try Data(contentsOf: databaseURL), changedElsewhere)
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1)

        // Following that message works: the reload takes the other app's
        // change as the baseline, and the retry merges the save and rekeys.
        do {
            try await vm.reloadDiscardingDraft()
                try await vm.changeMasterKey(
                newPassword: "rotated-master",
                newKeyFileData: nil,
                newKeyFileBookmarkData: nil,
                newKeyFileFilename: nil
            )

            let reopened = try KDBXParser.parse(
                data: try Data(contentsOf: databaseURL), password: "rotated-master", sessionKey: SymmetricKey(size: .bits256)
            )
            let titles = allEntryTitles(in: reopened)
            XCTAssertTrue(titles.contains("New Passkey"))
            XCTAssertTrue(titles.contains("Added In Another App"))
            XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        } catch {
            XCTFail(trace.failure(error, at: "pending-reload-and-retry"))
            throw error
        }
    }

    func testChangingTheMasterKeyOffersRecoveryForAnUnknownPendingMergeOutcome() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        // A save that fails for another reason than a changed file leaves the
        // pending save in place without a conflict to reload out of.
        let vm = DatabaseViewModel(
            databaseReference: reference,
            localSaveOperation: { _, _, _, _, _, _, _ in throw SaveError.saveContextUnavailable }
        )
        await vm.unlock(password: fixturePassword)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)

        do {
            DatabaseListStore.testUpsert(vm.databaseReference)
            try await vm.changeMasterKey(
                newPassword: "rotated-master",
                newKeyFileData: nil,
                newKeyFileBookmarkData: nil,
                newKeyFileFilename: nil
            )
            XCTFail("The pending save is still under the old key")
        } catch {
            XCTAssertEqual(error as? PendingLocalSaveStore.OwnershipError, .recoveryRequired)
        }
        XCTAssertEqual(try Data(contentsOf: databaseURL), original)
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1)
    }

    func testMergeWhoseSaveConflictsKeepsThePendingSave() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        DatabaseListStore.testUpsert(reference)
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let vm = diagnosticViewModel(reference, trace: trace)
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.state, .unlocked, trace.summary)
        XCTAssertNil(vm.pendingUploadMergeFailure, trace.summary)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)
        let changedElsewhere = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "Added In Another App")) }
        try changedElsewhere.write(to: databaseURL, options: .atomic)

        let result = await vm.mergePendingLocalSaves()

        XCTAssertEqual(result, .fileChangedSinceOpen)
        XCTAssertEqual(try Data(contentsOf: databaseURL), changedElsewhere, "The file moved on since this session opened it")
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1)
        XCTAssertNil(vm.pendingUploadMergeFailure, trace.summary)
        XCTAssertNil(vm.saveConflict)
        XCTAssertFalse(vm.isSaving)
        XCTAssertFalse(allEntryTitles(in: try XCTUnwrap(vm.rootGroup)).contains("New Passkey"))
    }

    func testBecomingActiveMergesAPendingSaveInsteadOfReplacingTheSharedCopy() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try DatabaseListStore.add(url: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let trace = TestDatabaseSupport.LocalPublicationTrace()
        let vm = diagnosticViewModel(reference, trace: trace)
        defer { vm.lock() }
        await vm.unlock(password: fixturePassword)
        XCTAssertEqual(vm.state, .unlocked, trace.summary)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)

        let worker = try XCTUnwrap(vm.refreshSharedDatabaseCacheIfPossible())
        let finished = expectation(description: "foreground merge worker finished")
        Task { await worker.value; finished.fulfill() }
        let joined = await XCTWaiter.fulfillment(of: [finished], timeout: 60)
        if joined != .completed {
            let owner = try? PendingLocalSaveStore.recovery(for: reference.id)
            let saved = try? Data(contentsOf: databaseURL)
            let cache = try? Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
            XCTFail("foreground worker timeout: state=\(vm.state) saving=\(vm.isSaving) mergeFailure=\(String(describing: vm.pendingUploadMergeFailure)) receipts=\(owner?.receipts.count.description ?? "unavailable") entries=\(owner?.entries.count.description ?? "unavailable") admission=\(owner?.admission != nil) revoked=\(owner?.isRevoked == true) cacheMatchesFile=\(cache == saved) trace=\(trace.summary)")
            worker.cancel()
            vm.lock()
            let stopped = expectation(description: "foreground worker stopped after cancellation")
            Task { await worker.value; stopped.fulfill() }
            guard await XCTWaiter.fulfillment(of: [stopped], timeout: 30) == .completed else {
                fatalError("Unquiesced foreground merge test task")
            }
            return
        }
        await worker.value
        let owner = try PendingLocalSaveStore.recovery(for: reference.id)
        let saved = try Data(contentsOf: databaseURL)
        let cached = try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference))
        XCTAssertEqual(vm.state, .unlocked, trace.summary)
        XCTAssertFalse(vm.isSaving, trace.summary)
        XCTAssertNil(vm.pendingUploadMergeFailure, trace.summary)
        XCTAssertTrue(owner.receipts.isEmpty, trace.summary)
        XCTAssertTrue(owner.entries.isEmpty, trace.summary)
        XCTAssertNil(owner.admission, trace.summary)
        XCTAssertFalse(owner.needsRecovery, trace.summary)
        XCTAssertTrue(try entryTitles(in: saved).contains("New Passkey"))
        XCTAssertEqual(cached, saved, trace.summary)
    }

    func testBecomingActiveWhileLockedLeavesThePendingSaveAndTheSharedCopy() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        let pending = try makeVariantData(of: original) { $0.entries.append(KPEntry(title: "New Passkey")) }
        try seedPendingSave(pending, for: reference)
        let vm = DatabaseViewModel(databaseReference: reference)

        let worker = try XCTUnwrap(vm.refreshSharedDatabaseCacheIfPossible())
        await worker.value

        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), pending)
        XCTAssertEqual(PendingLocalSaveStore.saves(for: reference.id).count, 1)
        XCTAssertEqual(try Data(contentsOf: databaseURL), original)
    }

    func testSharedCacheRefreshDoesNotWaitOnTheOwnerLockOnTheMainActor() async throws {
        let databaseURL = try makeScratchDatabaseCopy()
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        DatabaseListStore.testUpsert(reference)
        let vm = DatabaseViewModel(databaseReference: reference)
        // Another writer holds the owner flock, as a save does across file-provider IO and fsyncs.
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Thread {
            _ = try? PendingLocalSaveStore.withRelinkAuthorization(for: reference.id) {
                held.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        holder.start()
        XCTAssertEqual(held.wait(timeout: .now() + 5), .success)

        let started = Date.now
        let worker = vm.refreshSharedDatabaseCacheIfPossible()
        let blocked = Date.now.timeIntervalSince(started)
        release.signal()
        await worker?.value

        XCTAssertLessThan(blocked, 1, "The main actor waited on the owner lock")
    }

    // MARK: - Helpers

    @discardableResult
    private nonisolated func seedAcceptedSource(
        _ data: Data, for id: UUID, now: Date = .now, sourceID: UUID = UUID(), masterKeyChangedAt: Date? = nil
    ) throws -> PendingLocalSaveStore.PendingSave {
        let cache = PendingLocalSaveStore.sharedCopyURL(for: id)
        if !FileManager.default.fileExists(atPath: cache.path) {
            try writeAtomicallyAndDurably(Data(), to: cache, directoryAnchor: AppGroupContainer.url)
        }
        let baseline = FileDigest.sha512(try Data(contentsOf: cache))
        let prepared = try PendingLocalSaveStore.prepareSource(data, for: id, masterKeyChangedAt: masterKeyChangedAt,
            baseCacheSHA512: baseline, now: now, sourceID: sourceID)
        try writeAtomicallyAndDurably(data, to: cache, directoryAnchor: AppGroupContainer.url)
        guard PendingLocalSaveStore.activateSource(prepared) == .accepted else { throw PendingLocalSaveStore.OwnershipError.recoveryRequired }
        return prepared.save
    }

    private func assertSavesEqual(_ actual: [PendingLocalSaveStore.PendingSave], _ expected: [PendingLocalSaveStore.PendingSave],
        _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, message, file: file, line: line)
        for (observed, captured) in zip(actual, expected) {
            XCTAssertEqual(observed.databaseID, captured.databaseID, message, file: file, line: line)
            XCTAssertEqual(try PendingLocalSaveStore.targetIdentity(at: observed.fileURL),
                try PendingLocalSaveStore.targetIdentity(at: captured.fileURL), message, file: file, line: line)
        }
    }

    private struct SaveContext {
        let draft: DatabaseDraft
        let compositeKey: SymmetricKey
        let openTimeSHA512: Data
    }

    /// What the extension leaves behind: the saved bytes in the shared copy
    /// and the same bytes as a pending save.
    private func seedPendingSave(_ data: Data, for reference: DatabaseReference, now: Date = .now) throws {
        if !DatabaseListStore.databases.contains(where: { $0.id == reference.id }) { DatabaseListStore.testUpsert(reference) }
        _ = try seedAcceptedSource(data, for: reference.id, now: now, masterKeyChangedAt: reference.lastMasterKeyChangeAt)
    }

    private func diagnosticViewModel(_ reference: DatabaseReference, trace: TestDatabaseSupport.LocalPublicationTrace) -> DatabaseViewModel {
        DatabaseViewModel(databaseReference: reference, localPublicationFailure: { trace.record($0, $1) },
            localSaveOperation: { draft, ref, key, sha, reconciled, newKey, settings in
                trace.recordObservation("saver-start")
                var environment = LocalDatabaseSaver.Environment.live
                environment.localPublicationFailure = { trace.record($0, $1) }
                environment.replaceFileAtomically = { bytes, target, baseline, authorization in
                    var io = LocalDatabaseSaver.ReplacementIO()
                    io.observedFailure = { trace.record("replacement-" + $0, $1) }
                    return try LocalDatabaseSaver.replaceFileAtomically(bytes, at: target, expectedSHA512: baseline,
                        authorization: authorization, io: io)
                }
                let result = try await LocalDatabaseSaver.save(draft: draft, reference: ref, compositeKey: key,
                    openTimeSHA512: sha, reconciledRemoteSHA512: reconciled, kdfPolicy: .mainApp,
                    newCompositeKey: newKey, encryptionSettings: settings, environment: environment)
                switch result {
                case .saved(_, _, let receipt), .committedWithoutConfirmedDurability(_, _, let receipt, _):
                    trace.recordObservation("saver-result unconfirmed=\(result.hasUnconfirmedDurability) targetDurable=\(receipt?.targetDurabilityConfirmed == true) owner=\(String(describing: receipt?.mergeCompletion?.resolution)) bookmark=\(receipt?.mergeCompletion?.bookmark != nil)")
                case .indeterminate: trace.recordObservation("saver-indeterminate")
                case .conflict: trace.recordObservation("saver-conflict")
                }
                return result
            })
    }

    private func makeDirtySaveContext(data: Data, entryTitle: String) throws -> SaveContext {
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMeta(data: data, password: fixturePassword, sessionKey: sessionKey)
        let cleanDraft = DatabaseDraft(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey)
        let dirtyDraft = try cleanDraft.apply(
            .createEntry(
                parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup),
                draft: EntryDraftPayload(title: entryTitle, password: "secret-\(entryTitle)")
            )
        )
        return SaveContext(
            draft: dirtyDraft,
            compositeKey: KDBXCrypto.compositeKey(password: fixturePassword),
            openTimeSHA512: FileDigest.sha512(data)
        )
    }

    private func makeDirtyDraft(from viewModel: DatabaseViewModel, entryTitle: String) throws -> DatabaseDraft {
        let rootGroup = try XCTUnwrap(viewModel.rootGroup)
        let cleanDraft = DatabaseDraft(
            rootGroup: rootGroup,
            meta: KPMeta(
                recycleBin: rootGroup.recycleBinUUID.map { .group($0) }
            ),
            sessionKey: try XCTUnwrap(viewModel.sessionKey)
        )
        return try cleanDraft.apply(
            .createEntry(
                parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: rootGroup),
                draft: EntryDraftPayload(title: entryTitle, password: "secret-\(entryTitle)")
            )
        )
    }

    /// A database that opens with the fixture password but whose content
    /// differs from `data`, as another writer would leave it.
    private func makeVariantData(
        of data: Data,
        binaryPoolFields: [Data]? = nil,
        mutate: (KPGroup) -> Void
    ) throws -> Data {
        let compositeKey = try KDBXCrypto.compositeKey(password: fixturePassword, keyFileData: nil)
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parseWithMetaAndHeader(
            data: data,
            compositeKey: compositeKey,
            sessionKey: sessionKey,
            kdfPolicy: .mainApp
        )
        let visibleRoot = TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup) == parsed.rootGroup.id
            ? parsed.rootGroup
            : parsed.rootGroup.groups[0]
        mutate(visibleRoot)

        var header = parsed.header
        if let binaryPoolFields {
            header.innerHeaderBinaryFields = binaryPoolFields
        }
        return try KDBXWriter.write(
            rootGroup: parsed.rootGroup,
            meta: parsed.meta,
            compositeKey: compositeKey,
            header: header,
            sessionKey: sessionKey,
            kdfPolicy: .mainApp
        )
    }

    private func entryTitles(in data: Data) throws -> [String] {
        let root = try KDBXParser.parse(data: data, password: fixturePassword, sessionKey: SymmetricKey(size: .bits256))
        return allEntryTitles(in: root)
    }

    private func allEntryTitles(in group: KPGroup) -> [String] {
        group.entries.map(\.title) + group.groups.flatMap(allEntryTitles(in:))
    }

    private func makeScratchDatabaseCopy() throws -> URL {
        let fixtureURL = try TestDatabaseSupport.fixtureURL(bundle: Bundle(for: PendingLocalSaveTests.self))
        let scratchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true, attributes: nil)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: scratchDirectory)
        }
        let scratchURL = scratchDirectory.appendingPathComponent("pending-local-save.kdbx", isDirectory: false)
        try Data(contentsOf: fixtureURL).write(to: scratchURL, options: .atomic)
        return scratchURL
    }

    /// A container spelled `/private/...` as a device's group container is: Foundation drops `/private`
    /// from such a path only while it exists, so the container and a missing file inside it differ.
    private func makePrivateSpelledContainer() throws -> URL {
        // The sandboxed Mac host can still write its own folders under the per-user `/var/folders` directories.
        let darwinDirectories = [_CS_DARWIN_USER_TEMP_DIR, _CS_DARWIN_USER_CACHE_DIR].compactMap { name -> String? in
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard confstr(name, &buffer, buffer.count) > 0 else { return nil }
            return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
        }
        let candidates = [FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path] + darwinDirectories
        let bases = candidates.filter { $0.hasPrefix("/var/") }.map { "/private" + $0 } + ["/private/tmp"]
        for base in bases {
            let container = URL(fileURLWithPath: base, isDirectory: true)
                .appendingPathComponent("KeeForgeDeviceSpelling-\(UUID().uuidString)", isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)) != nil else { continue }
            addTeardownBlock { try? FileManager.default.removeItem(at: container) }
            if container.standardizedFileURL.path != container.path { return container }
        }
        throw XCTSkip("This host has no writable /private-spelled directory")
    }

    /// An anchor whose spelling resolves elsewhere, as a device's `/private/var` group container does.
    private func makeSymlinkedAnchor() throws -> (base: URL, real: URL, linked: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let real = base.appendingPathComponent("container", isDirectory: true)
        let linked = base.appendingPathComponent("linked-container", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        return (base, real, linked)
    }

    #if os(macOS)
    private func makeCloudReference() -> DatabaseReference {
        DatabaseReference(
            id: UUID(),
            nickname: nil,
            filename: "cloud.kdbx",
            bookmarkData: nil,
            keyFileBookmarkData: nil,
            keyFileFilename: nil,
            isQuickLaunch: false,
            lastOpenedAt: nil,
            addedAt: Date(timeIntervalSince1970: 0),
            colorTag: nil,
            legacyKeychainFilename: nil,
            isReadOnly: false,
            autoFillEnabled: true,
            source: .cloud(
                CloudSyncMetadata(
                    provider: CloudProviderKind.webDAV.rawValue,
                    accountId: "acct-pending-local-save",
                    fileId: "/Vaults/cloud.kdbx",
                    displayPath: "/Vaults/cloud.kdbx",
                    remoteContentHash: nil,
                    remoteModifiedAt: nil,
                    remoteRev: "rev-1",
                    lastSyncedAt: nil,
                    lastSyncIssue: nil
                )
            )
        )
    }
    #endif
}

private func normalizedPath(_ url: URL) -> String {
    resolvingSymlinks(url).path
}

private final class PendingEffectCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); defer { lock.unlock() }; value += 1 }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
