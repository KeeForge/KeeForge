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

    func testAsyncMeasureReturnsAndRethrows() async {
        let value = await PerformanceSignpost.measure(.unlockFileRead) { () async -> Int in
            await Task.yield()
            return 7
        }
        XCTAssertEqual(value, 7)
        do {
            try await PerformanceSignpost.measure(.save) { () async throws in throw Failure() }
            XCTFail("expected the body error")
        } catch {
            XCTAssertTrue(error is Failure)
        }
    }

    func testOverlappingIntervalsOfOnePhaseEndIndependently() {
        let first = PerformanceSignpost.begin(.save)
        let second = PerformanceSignpost.begin(.save)
        second.end()
        first.end()
    }

    /// Instruments groups intervals by name, so each phase needs its own.
    func testPhaseNamesAreDistinctAndNonEmpty() {
        let names = PerformanceSignpost.Phase.allCases.map { "\($0.name)" }
        XCTAssertFalse(names.contains(""))
        XCTAssertEqual(Set(names).count, names.count)
    }
}
