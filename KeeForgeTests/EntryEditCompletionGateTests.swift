import XCTest
@testable import KeeForge

final class EntryEditCompletionGateTests: XCTestCase {
    func testFinishDuringConflictHoldsEveryCompletionKindAndReleasesItOnceSettled() {
        let completions: [EntryEditCompletion] = [.saved, .created(UUID()), .deleted]

        for completion in completions {
            var gate = EntryEditCompletionGate()
            XCTAssertNil(gate.conflictSettled(true), "Settling with nothing held reports nothing")

            XCTAssertNil(gate.finish(completion, hasSaveConflict: true))
            XCTAssertEqual(gate.heldCompletion, completion)
            XCTAssertNil(gate.conflictSettled(false), "Still unsettled: the editor must stay open")
            XCTAssertEqual(gate.conflictSettled(true), completion)
            XCTAssertNil(gate.heldCompletion)
            XCTAssertNil(gate.conflictSettled(true), "A second settle must not report twice")
        }
    }

    func testFinishWithoutConflictReportsImmediately() {
        var gate = EntryEditCompletionGate()

        XCTAssertEqual(gate.finish(.saved, hasSaveConflict: false), .saved)
        XCTAssertNil(gate.heldCompletion)
    }

    func testRetryingSaveAfterCancelReportsThroughFinishNotTheHold() {
        // Alert Cancel keeps the conflict; the user hits Save again and it
        // succeeds. The direct path reports and drops the stale hold, so the
        // later settle cannot report a second time.
        var gate = EntryEditCompletionGate()
        _ = gate.finish(.saved, hasSaveConflict: true)

        XCTAssertEqual(gate.finish(.saved, hasSaveConflict: false), .saved)
        XCTAssertNil(gate.heldCompletion)
        XCTAssertNil(gate.conflictSettled(true))
    }

    func testReconflictKeepsTheLatestCompletionHeld() {
        var gate = EntryEditCompletionGate()
        _ = gate.finish(.saved, hasSaveConflict: true)
        _ = gate.finish(.deleted, hasSaveConflict: true)

        XCTAssertEqual(gate.conflictSettled(true), .deleted)
    }

    func testIsSettledRequiresNoConflictNoMergeResultAndCleanDraft() {
        XCTAssertTrue(EntryEditCompletionGate.isSettled(hasSaveConflict: false, isPresentingMergeResult: false, isDirty: false))
        XCTAssertFalse(EntryEditCompletionGate.isSettled(hasSaveConflict: true, isPresentingMergeResult: false, isDirty: false))
        XCTAssertFalse(
            EntryEditCompletionGate.isSettled(hasSaveConflict: false, isPresentingMergeResult: true, isDirty: false),
            "The merge summary/failure alerts present from the editor too; closing under them hits the same race"
        )
        XCTAssertFalse(
            EntryEditCompletionGate.isSettled(hasSaveConflict: false, isPresentingMergeResult: false, isDirty: true),
            "A conflict cleared ahead of a fresh write leaves the draft dirty; the editor waits for that write"
        )
    }

    func testMergeDeclinedThenCancelKeepsEditorOpen() {
        // Merge fails → failure alert → OK re-presents the conflict → Cancel.
        // The conflict never clears, so the completion stays held.
        var gate = EntryEditCompletionGate()
        _ = gate.finish(.saved, hasSaveConflict: true)

        XCTAssertNil(gate.conflictSettled(EntryEditCompletionGate.isSettled(hasSaveConflict: true, isPresentingMergeResult: true, isDirty: true)))
        XCTAssertNil(gate.conflictSettled(EntryEditCompletionGate.isSettled(hasSaveConflict: true, isPresentingMergeResult: false, isDirty: true)))
        XCTAssertEqual(gate.heldCompletion, .saved)
    }
}
