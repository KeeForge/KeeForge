import XCTest
@testable import KeeForge

/// Something else happens while a cloud database is being opened, saved or synced: the database list
/// refreshes, AutoFill was just used, a waiting upload finishes, another device saves. Every test runs on
/// every provider in `CloudServiceStandIns`, through the provider, coordinator, saver, uploader and session
/// store the app ships. 1.24.0 cancelled an unlock in this situation (#449).
@MainActor
final class CloudTimingTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        await reset()
    }

    override func tearDown() async throws {
        await reset()
        try await super.tearDown()
    }

    private func reset() async {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
    }

    // MARK: - While unlocking

    /// AutoFill records a new "last opened" date; the app then comes to the front, starts the unlock and
    /// reloads its list.
    func testUnlockingRightAfterUsingAutoFillOpensTheDatabase() async throws {
        for moment in CloudTestDevice.Moment.allCases {
            try await onEveryService { device in
                let opening = await device.startUnlock(heldAt: moment)
                DatabaseListStore.markDatabaseOpened(id: device.id)
                device.refreshList()
                await opening.release()

                device.expectUnlocked("AutoFill used \(moment)")
                try await device.expectASaveReachesTheService("After AutoFill")
            }
        }
    }

    /// A login saved from AutoFill uploads while the app unlocks, which gives the file a new revision.
    func testAWaitingUploadThatFinishesDuringTheUnlockKeepsIt() async throws {
        for moment in CloudTestDevice.Moment.allCases {
            try await onEveryService(cached: true) { device in
                try await device.saveFromAutoFill("From AutoFill")
                let opening = await device.startUnlock(heldAt: moment)
                let outcome = await device.uploadWaitingChanges()
                XCTAssertEqual(outcome.drainedDatabaseIDs, [device.id], "\(device.name): the waiting upload did not finish")
                device.refreshList()
                await opening.release()

                device.expectUnlocked("upload finished \(moment)")
                XCTAssertTrue(device.openTitles.contains("From AutoFill"), "\(device.name), \(moment)")
                try await device.expectASaveReachesTheService("After Upload")
                let onService = try await device.serviceTitles()
                XCTAssertTrue(onService.contains("From AutoFill"), "\(device.name), \(moment)")
            }
        }
    }

    /// The bytes being opened are one revision behind when the unlock ends, so the next save must not replace
    /// the other device's change.
    func testAnotherDeviceSavingDuringTheUnlockIsNeverOverwritten() async throws {
        try await onEveryService { device in
            let gate = SaveGate()
            device.transfers.holdNextDownload(on: gate)
            let opening = Task { await device.session.unlock(password: CloudTestDevice.password) }
            await gate.waitUntilStarted()
            try await device.saveOnAnotherDevice("From Elsewhere")
            device.refreshList()
            await gate.open()
            await opening.value

            device.expectUnlocked("another device saved")
            try await device.add("Mine")
            _ = await device.uploadWaitingChanges()
            let onService = try await device.serviceTitles()
            XCTAssertTrue(onService.contains("From Elsewhere"), "\(device.name): the other device's change was overwritten")
            XCTAssertTrue(try device.deviceTitles().contains("Mine"), "\(device.name): this device's change was lost")
        }
    }

    // MARK: - While saving

    func testAListRefreshDuringAnUploadKeepsTheSaveAndTheNextOne() async throws {
        try await onEveryService { device in
            await device.unlock()
            try await device.add("First")
            let upload = await device.startHeldUpload()
            DatabaseListStore.markDatabaseOpened(id: device.id)
            device.refreshList()
            let outcome = await upload.release()

            XCTAssertEqual(outcome.drainedDatabaseIDs, [device.id], "\(device.name): \(String(describing: outcome.userIssue))")
            device.refreshList()
            device.expectUnlocked("list refreshed during an upload")
            let onService = try await device.serviceTitles()
            XCTAssertTrue(onService.contains("First"), device.name)
            try await device.expectASaveReachesTheService("Second")
        }
    }

    func testSyncNowDuringAnUploadKeepsTheSave() async throws {
        try await onEveryService { device in
            await device.unlock()
            try await device.add("Uploading")
            let upload = await device.startHeldUpload()
            await device.session.syncCloudNow()
            let outcome = await upload.release()

            XCTAssertEqual(outcome.drainedDatabaseIDs, [device.id], "\(device.name): \(String(describing: outcome.userIssue))")
            device.refreshList()
            device.expectUnlocked("Sync Now during an upload")
            XCTAssertTrue(device.openTitles.contains("Uploading"), device.name)
            let onService = try await device.serviceTitles()
            XCTAssertTrue(onService.contains("Uploading"), device.name)
            try await device.expectASaveReachesTheService("After Sync")
        }
    }

    func testAnotherDeviceSavingDuringAnUploadIsNeverOverwritten() async throws {
        try await onEveryService { device in
            await device.unlock()
            try await device.add("Mine")
            let upload = await device.startHeldUpload()
            try await device.saveOnAnotherDevice("From Elsewhere")
            let outcome = await upload.release()

            XCTAssertTrue(outcome.drainedDatabaseIDs.isEmpty, "\(device.name): a refused upload was reported as sent")
            let onService = try await device.serviceTitles()
            XCTAssertTrue(onService.contains("From Elsewhere"), "\(device.name): the other device's change was overwritten")
            XCTAssertTrue(try device.deviceTitles().contains("Mine"), "\(device.name): this device's change was lost")
            XCTAssertFalse(try PendingUploadQueue.readJournal(for: device.id).isEmpty, "\(device.name): nothing is left to merge")
            device.refreshList()
            device.expectUnlocked("another device saved during an upload")
        }
    }

    // MARK: - Harness

    private func onEveryService(cached: Bool = false, _ body: (CloudTestDevice) async throws -> Void) async throws {
        let bytes = try CloudTestDevice.quickToOpenDatabase()
        for service in CloudServiceStandIns.all(holding: bytes) {
            defer { service.close() }
            let device = try CloudTestDevice(service: service, cachedCopy: cached ? bytes : nil)
            do { try await body(device) } catch { XCTFail("\(device.name): \(error)") }
            device.session.lock()
            await resetCredentialIdentityStoreState()
        }
    }
}
