import XCTest

/// A local database across an update. On a real iPhone or in a simulator.
final class UpgradeCheckUITests: UpgradeCheckCase {
    override var database: String { "upgrade-check" }
    private let original = "GitHub", savedBefore = "GitHub Before Update", savedAfter = "GitHub After Update"

    func testBeforeUpdate() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test", withExtension: "kdbx"))
        let payload = [["filename": "\(database).kdbx", "base64": try Data(contentsOf: url).base64EncodedString()]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        launch(seeding: json)
        step("upgrade", "the shipped version saves a local database") {
            try need(app.buttons["database.row"].firstMatch, "the seeded database", timeout: 30)
            launch()
            try openAndUnlock()
            try rename(original, to: savedBefore)
            try checkNoAlert("after saving")
            app.buttons.matching(identifier: "lock.button").firstMatch.tap()
            pause(2)
            return "saved '\(savedBefore)'"
        }
    }

    func testAfterUpdate() {
        step("upgrade", "the candidate opens that database without an alert") {
            launch()
            try openAndUnlock()
            pause(3)
            try checkNoAlert("after unlocking")
            try openWork()
            try need(row(savedBefore), "the change saved before the update")
            attachScreen("unlocked after the update")
            return "'\(savedBefore)' is there"
        }
        step("upgrade", "the candidate saves, and the change survives a relaunch") {
            try rename(savedBefore, to: savedAfter)
            try checkNoAlert("after saving")
            launch()
            try openAndUnlock()
            try openWork()
            try need(row(savedAfter), "the change saved after the update")
            try checkNoAlert("after relaunching")
            return "'\(savedAfter)' is there after a relaunch"
        }
    }
}
