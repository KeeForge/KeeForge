#if os(macOS)
import XCTest
@testable import KeeForge

@MainActor
final class MacIconPickerModelTests: XCTestCase {
    func testGroupOffersOnlyStandardIconsAndUseRequiresAValidChange() {
        let model = MacIconPickerModel(purpose: .group, selection: .standard(iconID: 48),
                                       customIcons: [.init(id: UUID(), data: Data([1]))], websiteURL: "https://example.com")
        XCTAssertTrue(model.customIcons.isEmpty)
        XCTAssertNil(model.websiteHost)
        XCTAssertEqual(model.standardIconIDs, KPEntry.standardIconNames.keys.sorted())
        XCTAssertFalse(model.canUse)
        model.selection = .standard(iconID: 1)
        XCTAssertTrue(model.canUse)
        model.selection = .custom(uuid: UUID())
        XCTAssertFalse(model.canUse)
        model.selection = .standard(iconID: -1)
        XCTAssertFalse(model.canUse)
    }

    func testAProtectedWebsiteKeepsTheDownloadButHidesItsHost() {
        let model = MacIconPickerModel(purpose: .entry, selection: .standard(iconID: 0),
                                       websiteURL: "https://example.com", isWebsiteURLProtected: true)
        XCTAssertEqual(model.websiteHost, "example.com")
        XCTAssertNil(model.shownWebsiteHost)
        let open = MacIconPickerModel(purpose: .entry, selection: .standard(iconID: 0), websiteURL: "https://example.com")
        XCTAssertEqual(open.shownWebsiteHost, "example.com")
    }

    func testEntryCustomSelectionRefreshAndSuccessfulDownload() async {
        let first = DatabaseViewModel.CustomIcon(id: UUID(), data: Data([1]))
        let second = DatabaseViewModel.CustomIcon(id: UUID(), data: Data([2]))
        let model = MacIconPickerModel(purpose: .entry, selection: .custom(uuid: first.id),
                                       customIcons: [first, second], websiteURL: "https://example.com")
        defer { model.end() }
        XCTAssertFalse(model.canUse)
        model.selection = .custom(uuid: second.id)
        XCTAssertTrue(model.canUse)
        model.refreshCustomIcons([first])
        XCTAssertFalse(model.canUse)
        model.selection = .standard(iconID: 1)

        let gate = SaveGate()
        defer { Task { await gate.open() } }
        let completed = expectation(description: "Download completed")
        var completions = 0
        model.download({
            await gate.signalStarted()
            await gate.waitUntilOpen()
        }) {
            completions += 1
            completed.fulfill()
        }
        await gate.waitUntilStarted()
        XCTAssertTrue(model.isDownloading)
        XCTAssertFalse(model.canUse)

        await gate.open()
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(completions, 1)
        XCTAssertFalse(model.isDownloading)
        XCTAssertNil(model.errorMessage)
    }

    func testEntryHostDownloadFailureAndEndRejectLateCompletion() async {
        let model = MacIconPickerModel(purpose: .entry, selection: .standard(iconID: 0), websiteURL: "https://example.com/private?q=secret")
        XCTAssertEqual(model.websiteHost, "example.com")
        var completed = false
        let failed = expectation(description: "Download failure settled")
        @MainActor final class DownloadObserver {
            func watch(_ model: MacIconPickerModel, settled: XCTestExpectation) {
                if !model.isDownloading {
                    settled.fulfill()
                    return
                }
                withObservationTracking { _ = model.isDownloading } onChange: {
                    Task { @MainActor in self.watch(model, settled: settled) }
                }
            }
        }
        let observer = DownloadObserver()
        model.download({ throw SaveError.saveContextUnavailable }) { completed = true }
        observer.watch(model, settled: failed)
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertFalse(model.isDownloading)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(completed)

        // End while a download is in flight: both a late return and a late throw must be dropped.
        for throwsLateError in [false, true] {
            let lateModel = MacIconPickerModel(purpose: .entry, selection: .standard(iconID: 0), websiteURL: "https://example.com")
            let gate = SaveGate()
            let finished = expectation(description: "Late download finished (\(throwsLateError))")
            var lateCompleted = false
            lateModel.download({
                await gate.signalStarted()
                await gate.waitUntilOpen()
                defer { finished.fulfill() }
                if throwsLateError { throw SaveError.saveContextUnavailable }
            }) { lateCompleted = true }
            await gate.waitUntilStarted()
            XCTAssertTrue(lateModel.isDownloading)
            lateModel.end()
            await gate.open()
            await fulfillment(of: [finished], timeout: 5)
            await Task.yield()
            XCTAssertFalse(lateCompleted)
            XCTAssertNil(lateModel.errorMessage)
            lateModel.selection = .standard(iconID: 1)
            XCTAssertFalse(lateModel.canUse)
        }
    }
}
#endif
