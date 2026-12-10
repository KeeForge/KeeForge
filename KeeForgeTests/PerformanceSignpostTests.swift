import XCTest
@testable import KeeForge

final class PerformanceSignpostTests: XCTestCase {
    private struct Failure: Error {}

    func testMeasureReturnsTheBodyResult() {
        XCTAssertEqual(PerformanceSignpost.measure(.modelBuild) { 42 }, 42)
    }

    func testMeasureRethrowsTheBodyError() {
        XCTAssertThrowsError(try PerformanceSignpost.measure(.xmlParse) { throw Failure() }) { error in
            XCTAssertTrue(error is Failure)
        }
    }

    /// Instruments groups intervals by name, so each phase needs its own.
    func testPhaseNamesAreDistinctAndNonEmpty() {
        let names = PerformanceSignpost.Phase.allCases.map { "\($0.name)" }
        XCTAssertFalse(names.contains(""))
        XCTAssertEqual(Set(names).count, names.count)
    }
}
