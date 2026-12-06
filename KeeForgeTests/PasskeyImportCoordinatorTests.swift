import XCTest
@testable import KeeForge

@MainActor
final class PasskeyImportCoordinatorTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAnImportForAnUnlockedDatabaseOpensAfterTheDeferralAndOwnsTheExportOnceOnScreen() throws {
        let routing = makeCoordinator()
        let owner = NSObject()
        let unlocked = session(owner)
        let token = UUID()

        routing.receive(token: token, destination: unlocked)
        XCTAssertNil(routing.presentedImport, "a sheet raised at once could be dropped")
        try completeDeferred(routing)

        let pending = try XCTUnwrap(routing.presentedImport)
        XCTAssertEqual(pending.token, token)
        XCTAssertTrue(routing.canShowImport(id: pending.id, session: unlocked))
        XCTAssertFalse(routing.canShowImport(id: pending.id, session: session(NSObject())))
        routing.importDidAppear(id: pending.id, session: unlocked)
        XCTAssertNil(routing.pendingImport)

        routing.finishImport(id: pending.id)
        XCTAssertNil(routing.presentedImport)
        XCTAssertNil(routing.destinationDatabaseID)
    }

    func testAnImportWithoutAnUnlockedDatabaseWaitsForTheFirstUnlock() throws {
        let routing = makeCoordinator()
        let owner = NSObject()

        routing.receive(token: UUID(), destination: nil)
        XCTAssertEqual(routing.alert, .unlockNeeded)
        routing.updateSession(session(owner, isUnlocked: false))
        XCTAssertNil(routing.destinationDatabaseID, "a locked database is not a destination yet")

        let unlocked = session(owner, lockCycleID: 1)
        routing.updateSession(unlocked)
        XCTAssertNil(routing.alert)
        XCTAssertEqual(routing.destinationDatabaseID, unlocked.databaseID)
        try completeDeferred(routing)
        XCTAssertNotNil(routing.presentedImport)
    }

    func testALockBeforeTheScreenAppearsKeepsTheImportForTheNextUnlock() throws {
        let routing = makeCoordinator()
        let owner = NSObject()
        let first = session(owner)
        routing.receive(token: UUID(), destination: first)
        try completeDeferred(routing)
        let pending = try XCTUnwrap(routing.presentedImport)

        routing.updateSession(session(owner, lockCycleID: 1, isUnlocked: false))
        XCTAssertNil(routing.presentedImport)
        XCTAssertEqual(routing.pendingImport?.id, pending.id)

        let second = session(owner, lockCycleID: 1)
        routing.updateSession(second)
        try completeDeferred(routing)
        XCTAssertEqual(routing.presentedImport?.id, pending.id)
        XCTAssertFalse(routing.canShowImport(id: pending.id, session: first))
        XCTAssertTrue(routing.canShowImport(id: pending.id, session: second))
    }

    func testALockAfterTheScreenReadTheExportEndsTheImport() throws {
        let routing = makeCoordinator()
        let owner = NSObject()
        let unlocked = session(owner)
        routing.receive(token: UUID(), destination: unlocked)
        try completeDeferred(routing)
        let pending = try XCTUnwrap(routing.presentedImport)
        routing.importDidAppear(id: pending.id, session: unlocked)

        routing.updateSession(session(owner, lockCycleID: 1, isUnlocked: false))

        XCTAssertNil(routing.presentedImport)
        XCTAssertNil(routing.pendingImport)
        routing.updateSession(session(owner, lockCycleID: 1))
        XCTAssertNil(routing.deferredPresentation, "the export cannot be read again")
    }

    func testAnotherDatabaseEndsAnImportBoundToTheFirst() throws {
        let routing = makeCoordinator()
        let unlocked = session(NSObject())
        routing.receive(token: UUID(), destination: unlocked)
        let staleRequest = try XCTUnwrap(routing.deferredPresentation?.id)

        routing.updateSession(session(NSObject()))
        routing.completeDeferredPresentation(id: staleRequest)

        XCTAssertNil(routing.presentedImport)
        XCTAssertNil(routing.pendingImport)
        XCTAssertNil(routing.destinationDatabaseID)
    }

    func testALaunchPresentationHoldsTheImportUntilItEnds() throws {
        let routing = makeCoordinator()
        routing.isLaunchPresentationPending = true
        let unlocked = session(NSObject())

        routing.receive(token: UUID(), destination: unlocked)
        XCTAssertNil(routing.deferredPresentation)
        XCTAssertNil(routing.alert)

        routing.isLaunchPresentationPending = false
        routing.resumeAfterLaunchPresentation()
        try completeDeferred(routing)
        XCTAssertNotNil(routing.presentedImport)
    }

    func testAnImportNobodyUnlocksForExpiresWithAnAlert() throws {
        let routing = makeCoordinator()
        routing.receive(token: UUID(), destination: nil)
        routing.alert = nil

        now += PendingPasskeyImport.lifetime + 1
        XCTAssertTrue(routing.discardExpiredImport())
        XCTAssertNil(routing.pendingImport)
        try completeDeferred(routing)
        XCTAssertEqual(routing.alert, .expired)

        routing.updateSession(session(NSObject()))
        XCTAssertNil(routing.deferredPresentation)
        XCTAssertNil(routing.presentedImport)
    }

    func testANewExportReplacesTheOneWaiting() throws {
        let routing = makeCoordinator()
        let unlocked = session(NSObject())
        routing.receive(token: UUID(), destination: unlocked)
        let replacement = UUID()

        routing.receive(token: replacement, destination: unlocked)
        try completeDeferred(routing)

        XCTAssertEqual(routing.presentedImport?.token, replacement)
    }

    // MARK: - Helpers

    private func makeCoordinator() -> PasskeyImportCoordinator {
        PasskeyImportCoordinator(now: { [unowned self] in now })
    }

    private func session(_ owner: NSObject, lockCycleID: Int = 0, isUnlocked: Bool = true) -> PasskeyImportCoordinator.Session {
        let databaseID = databaseIDs[ObjectIdentifier(owner)] ?? registerDatabaseID(for: owner)
        return PasskeyImportCoordinator.Session(
            databaseID: databaseID,
            identity: ObjectIdentifier(owner),
            lockCycleID: lockCycleID,
            isUnlocked: isUnlocked
        )
    }

    private var databaseIDs: [ObjectIdentifier: UUID] = [:]
    /// Keeps each owner alive, so its identifier is never reused within a test.
    private var owners: [NSObject] = []

    private func registerDatabaseID(for owner: NSObject) -> UUID {
        let id = UUID()
        databaseIDs[ObjectIdentifier(owner)] = id
        owners.append(owner)
        return id
    }

    private func completeDeferred(_ routing: PasskeyImportCoordinator, file: StaticString = #filePath, line: UInt = #line) throws {
        let request = try XCTUnwrap(routing.deferredPresentation, file: file, line: line)
        routing.completeDeferredPresentation(id: request.id)
    }
}
