#if os(macOS)
import AppKit
import XCTest
@testable import KeeForge

@MainActor
final class MacPasswordImportSheetTests: XCTestCase {
    func testPickedURLLoadsOnceAndImportDiscardsPlaintextAndShowsFinishedHeading() async throws {
        let database = try await makeDatabase()
        defer { database.lockRequest(force: true) }
        let url = URL(fileURLWithPath: "/picked/Passwords.csv")
        let reads = ReadRecorder()
        let preview = try ApplePasswordsCSVImporter.preview(from: Data("Title,URL,Username,Password,Notes,OTPAuth\nImported,https://example.com,me,secret,,\n".utf8))
        let panels = MacFilePanels(present: { _, _ in url })
        let presentation = MacWorkspacePresentation()
        MacWorkspaceCommands(session: database, presentation: presentation).importPasswords()
        XCTAssertTrue(presentation.passwordImport, "File ▸ Import Passwords… requests the sheet, which stays requested while it is up")
        let importer = MacPasswordImportSheet(session: database, presentation: presentation, panels: panels,
            fileLoader: { picked in
                await reads.record(picked)
                return preview
            })
        defer { importer.discard() }
        importer.chooseFile()
        try await waitUntil("Preview loaded and confirmation enabled") {
            importer.model.preview != nil && importer.shell.canConfirm
        }
        _ = try XCTUnwrap(importer.model.preview, "The open sheet reads the picked file")
        let initialReads = await reads.urls()
        XCTAssertEqual(initialReads, [url])
        XCTAssertTrue(importer.shell.canConfirm)
        importer.confirm()
        try await waitUntil("Import finished") {
            importer.model.summary != nil && importer.shell.window?.title == String(localized: "Import Finished")
        }
        XCTAssertNil(importer.model.preview)
        XCTAssertNil(importer.model.fileName)
        let finalReads = await reads.urls()
        XCTAssertEqual(finalReads, [url], "Import uses the preview without reading or copying the CSV again")
        XCTAssertEqual(importer.shell.window?.title, String(localized: "Import Finished"))
        XCTAssertTrue(database.visibleRootGroup?.allEntries.contains(where: { $0.title == "Imported" }) == true)
    }

    func testFrozenConfirmationCannotImportAndCloseOrLockDropsThePreview() async throws {
        for lock in [false, true] {
            let database = try await makeDatabase()
            let state = MacWorkspacePresentation()
            let importer = MacPasswordImportSheet(session: database, presentation: state)
            defer {
                importer.discard()
                database.lockRequest(force: true)
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
            try Data("Title,URL,Username,Password,Notes,OTPAuth\nImported,,me,secret,,\n".utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            await importer.model.loadFile(at: url)
            XCTAssertNotNil(importer.model.preview, "Precondition: preview loaded before freeze/close")
            state.beginNewEntry(in: database)
            importer.confirm()
            await settle()
            XCTAssertNil(importer.model.summary)
            XCTAssertFalse(database.visibleRootGroup?.allEntries.contains(where: { $0.title == "Imported" }) == true)
            state.closeEntryEditor()
            XCTAssertNotNil(importer.model.preview, "Precondition: preview still loaded before close or lock")
            let window = NSWindow()
            importer.shell.presentWindow = { _, _, _ in }
            importer.shell.begin(on: window) { _ in }
            if lock { database.lockRequest(force: true); await settle() }
            else { importer.shell.performCancel() }
            XCTAssertNil(importer.model.preview)
            XCTAssertNil(importer.model.fileName)
        }
    }

    private func waitUntil(_ description: String, condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), description)
    }

    private func makeDatabase() async throws -> DatabaseViewModel {
        let url = try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self))
        let database = DatabaseViewModel(databaseReference: try TestDatabaseSupport.makeReference(for: url, autoFillEnabled: false),
            localSaveOperation: { _, _, _, hash, _, _, _ in .saved(newSHA512: hash) },
            quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false })
        await database.unlock(password: "testpassword123")
        XCTAssertEqual(database.state, .unlocked)
        return database
    }

    private func settle() async { for _ in 0..<12 { await Task { @MainActor in }.value } }

    private actor ReadRecorder {
        private var picked: [URL] = []
        func record(_ url: URL) { picked.append(url) }
        func urls() -> [URL] { picked }
    }
}
#endif
