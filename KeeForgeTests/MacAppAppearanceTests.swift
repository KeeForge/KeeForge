#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import KeeForge

@MainActor
final class MacAppAppearanceTests: XCTestCase {
    func testTheSettingReachesTheAppAndFollowsEveryChange() async {
        let center = NotificationCenter()
        var mode = SettingsService.AppearanceMode.dark
        var applied: [NSAppearance.Name?] = []
        var readCount = 0
        var onRead: (() -> Void)?
        let seam = MacAppAppearance(notificationCenter: center, readMode: {
            readCount += 1
            onRead?()
            return mode
        }, setAppearance: { applied.append($0?.name) })
        seam.start()
        XCTAssertEqual(applied, [.darkAqua], "Applied once at launch")
        XCTAssertEqual(readCount, 1)

        func postAndWaitForRead(_ label: String) async {
            let target = readCount + 1
            let read = expectation(description: label)
            onRead = {
                if readCount >= target {
                    onRead = nil
                    read.fulfill()
                }
            }
            center.post(name: UserDefaults.didChangeNotification, object: nil)
            await fulfillment(of: [read], timeout: 5)
        }

        for (next, expected) in [(SettingsService.AppearanceMode.light, NSAppearance.Name?.some(.aqua)),
                                 (.system, nil), (.dark, .darkAqua)] {
            mode = next
            let count = applied.count
            await postAndWaitForRead(next.rawValue)
            XCTAssertEqual(applied.count, count + 1, next.rawValue)
            XCTAssertEqual(applied.last ?? nil, expected, next.rawValue)
        }

        await postAndWaitForRead("unrelated defaults change")
        XCTAssertEqual(applied.count, 4, "An unrelated defaults change leaves the appearance alone")
    }

    func testStartingTwiceObservesOnce() async {
        let center = NotificationCenter()
        var mode = SettingsService.AppearanceMode.system
        var readCount = 0
        var setterCalls = 0
        let read = expectation(description: "Single observer reads once")
        let seam = MacAppAppearance(notificationCenter: center, readMode: {
            readCount += 1
            if readCount == 2 { read.fulfill() }
            return mode
        }, setAppearance: { _ in setterCalls += 1 })
        seam.start()
        seam.start()
        XCTAssertEqual(readCount, 1, "Second start must neither re-apply nor register a second observer")
        mode = .light
        center.post(name: UserDefaults.didChangeNotification, object: nil)
        await fulfillment(of: [read], timeout: 5)
        await Task.yield()
        XCTAssertEqual(readCount, 2)
        XCTAssertEqual(setterCalls, 2)
    }

    func testTheEditorSavingScrimDimsHarderInDark() throws {
        func alpha(_ name: NSAppearance.Name) throws -> CGFloat {
            var value: CGFloat = 0
            try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                value = MacEntryEditorHeaderLayout.savingScrimColor.usingColorSpace(.sRGB)?.alphaComponent ?? 0
            }
            return value
        }
        XCTAssertEqual(try alpha(.aqua), 0.14, accuracy: 0.001)
        XCTAssertEqual(try alpha(.darkAqua), 0.45, accuracy: 0.001)
    }

    func testTheLockedTileShadowIsPlainBlackInDark() {
        XCTAssertEqual(MacLockedPageHeader.tileShadow(for: .dark), Color.black.opacity(0.45))
        XCTAssertNotEqual(MacLockedPageHeader.tileShadow(for: .light), MacLockedPageHeader.tileShadow(for: .dark))
    }
}

final class MacEntryEditorHeaderLayoutTests: XCTestCase {
    func testCompactWidthShrinksTheButtonsAndDropsTheShortcutHint() {
        let regular = MacEntryEditorHeaderLayout(metrics: .forWidth(600))
        XCTAssertEqual(regular.controlSize, .large)
        XCTAssertTrue(regular.showsShortcutHint)
        let compact = MacEntryEditorHeaderLayout(metrics: .forWidth(440))
        XCTAssertEqual(compact.controlSize, .regular)
        XCTAssertFalse(compact.showsShortcutHint)
    }
}
#endif
