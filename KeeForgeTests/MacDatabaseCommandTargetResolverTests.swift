#if os(macOS)
import AppKit
import XCTest
@testable import KeeForge

@MainActor
final class MacDatabaseCommandTargetResolverTests: XCTestCase {
    private final class Target {}

    private let databaseA = NSWindow()
    private let databaseB = NSWindow()
    private let launcher = NSWindow()
    private let settings = NSWindow()
    private let targetA = Target()
    private let targetB = Target()

    func testResolvesTargetAcrossWindowAndSheetHierarchy() {
        let databaseSheet = ResolverSheetWindow()
        databaseSheet.owner = databaseB
        let nestedSheet = ResolverSheetWindow()
        nestedSheet.owner = databaseSheet
        let launcherSheet = ResolverSheetWindow()
        launcherSheet.owner = launcher

        let rows: [(String, NSWindow?, NSWindow?, Target?)] = [
            ("key database A beats main B", databaseA, databaseB, targetA),
            ("key database B beats main A", databaseB, databaseA, targetB),
            ("sheet on database B", databaseSheet, databaseA, targetB),
            ("nested sheet on database B", nestedSheet, databaseA, targetB),
            ("auxiliary key window uses main database A", settings, databaseA, targetA),
            ("auxiliary key window with no main", settings, nil, nil),
            ("auxiliary key window with launcher main", settings, launcher, nil),
            ("no key window falls back to main database B", nil, databaseB, targetB),
            ("launcher key window suppresses commands", launcher, databaseA, nil),
            ("sheet on launcher suppresses commands", launcherSheet, databaseA, nil),
            ("no key or main window", nil, nil, nil),
        ]

        for (label, key, main, expected) in rows {
            XCTAssertTrue(resolve(key: key, main: main) === expected, label)
        }
    }

    private func resolve(key: NSWindow?, main: NSWindow?) -> Target? {
        let targets: [ObjectIdentifier: Target] = [
            ObjectIdentifier(databaseA): targetA, ObjectIdentifier(databaseB): targetB,
        ]
        return MacDatabaseCommandTargetResolver(keyWindow: key, mainWindow: main, launcherWindow: launcher,
            target: { targets[ObjectIdentifier($0)] }).resolve()
    }
}

@MainActor
private final class ResolverSheetWindow: NSWindow {
    weak var owner: NSWindow?
    override var sheetParent: NSWindow? { owner }
}
#endif
