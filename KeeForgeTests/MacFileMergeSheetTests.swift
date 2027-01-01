#if os(macOS)
import AppKit
import XCTest
@testable import KeeForge

@MainActor
final class MacFileMergeSheetTests: XCTestCase {
    func testTheDefaultButtonFollowsTheStepAndClosingDropsTheFile() async throws {
        let bundle = Bundle(for: Self.self)
        let database = DatabaseViewModel(
            databaseReference: try TestDatabaseSupport.makeReference(for: KDBXTestFixture.test.url(in: bundle), autoFillEnabled: false),
            localSaveOperation: { _, _, _, hash, _, _, _ in .saved(newSHA512: hash) },
            quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false })
        await database.unlock(password: KDBXTestFixture.test.password)
        defer { database.lockRequest(force: true) }
        let presentation = MacWorkspacePresentation()
        presentation.fileMerge = true
        // Another password than the open database's, so the sheet asks for it.
        let picked = try KDBXTestFixture.demo.url(in: bundle)
        let sheet = MacFileMergeSheet(session: database, presentation: presentation, panels: MacFilePanels(present: { _, _ in picked }))
        defer { sheet.discard() }
        XCTAssertEqual(sheet.shell.defaultButton.title, String(localized: "Merge"))
        XCTAssertFalse(sheet.shell.canConfirm)

        sheet.chooseFile()
        try await waitUntil { sheet.model.needsKey && sheet.shell.defaultButton.title == String(localized: "Open") }
        XCTAssertFalse(sheet.shell.canConfirm, "Nothing to open it with yet")
        sheet.model.password = KDBXTestFixture.demo.password
        try await waitUntil { sheet.shell.canConfirm }
        sheet.confirm()
        try await waitUntil { sheet.model.errorMessage != nil && !sheet.shell.isBusy }
        XCTAssertNil(sheet.model.changes, "An unrelated database is refused")
        XCTAssertEqual(sheet.shell.defaultButton.title, String(localized: "Merge"))

        sheet.chooseFile()
        try await waitUntil { sheet.model.needsKey }
        sheet.model.password = "typed"
        let window = NSWindow()
        sheet.shell.presentWindow = { _, _, _ in }
        sheet.shell.begin(on: window) { _ in }
        sheet.shell.performCancel()
        XCTAssertEqual(sheet.model.password, "")
        XCTAssertNil(sheet.model.fileName)
        XCTAssertFalse(sheet.model.needsKey)
    }

    private func waitUntil(line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), line: line)
    }
}
#endif
