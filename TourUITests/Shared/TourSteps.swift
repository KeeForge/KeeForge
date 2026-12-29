import XCTest

/// A step's own reason for failing.
struct TourFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The XCTest failures raised since the last `drain`, so a step also fails when a shared helper's
/// assertion does. `XCTestCase.record` can run on any thread.
final class TourIssueLog: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ issue: XCTIssue) {
        // XCTest also records runtime warnings, which do not fail a test.
        guard issue.severity != .warning else { return }
        lock.withLock { messages.append(issue.compactDescription) }
    }
    func drain() -> [String] { lock.withLock { defer { messages = [] }; return messages } }
}

/// One release-tour test: a list of steps that each report on one checklist item and carry on.
///
/// Never assert in an `async` tearDown: with `continueAfterFailure = false` XCTest interrupts the
/// test by unwinding the main thread, which deadlocks the runner there. Steps fail inside the test.
@MainActor
protocol TourTest: XCTestCase {
    var app: XCUIApplication! { get }
    var tourIssues: TourIssueLog { get }
    var tourPlatform: String { get }
    /// Leaves whatever a failed step had open, so the next one can start.
    func recoverAfterFailedStep()
}

extension TourTest {
    /// Runs one step of checklist item `item` and prints its result for `tour.py summary`, which
    /// finds the declared steps in the source: keep `item` and `title` literals on this call's line.
    func step(_ item: String, _ title: String, _ body: () throws -> String) {
        _ = tourIssues.drain()
        XCTContext.runActivity(named: "\(item): \(title)") { _ in
            var detail = ""
            var failures: [String] = []
            do { detail = try body() } catch { failures = ["\(error)"] }
            // Already recorded by XCTest; a thrown error is not.
            let recorded = tourIssues.drain()
            if let thrown = failures.first { XCTFail("\(item), \(title): \(thrown)") }
            failures += recorded
            _ = tourIssues.drain()
            report(failures.isEmpty ? "PASS" : "FAIL", item, title, failures.isEmpty ? detail : failures.joined(separator: "; "))
            guard !failures.isEmpty else { return }
            attachScreen("failed \(item) \(title)")
            attach(app.debugDescription, named: "hierarchy \(item) \(title)")
            recoverAfterFailedStep()
        }
    }

    /// `step` for the checklist item of the server the test runs against (`"service"` in `checklist.json`).
    func serviceStep(_ service: TourServer.Service, _ title: String, _ body: () throws -> String) {
        step("everyday-\(service.rawValue)", title, body)
    }

    private func report(_ result: String, _ item: String, _ title: String, _ detail: String) {
        let line = detail.replacingOccurrences(of: "|", with: "/").split(whereSeparator: \.isNewline).joined(separator: " ")
        print("TOUR|\(result)|\(tourPlatform)|\(item)|\(title)|\(line.prefix(1200))")
    }

    // MARK: - Checks

    func check(_ condition: Bool, _ message: @autoclosure () throws -> String) throws {
        if !condition { throw TourFailure(try message()) }
    }

    @discardableResult
    func need(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 10) throws -> XCUIElement {
        guard element.waitForExistence(timeout: timeout) else { throw TourFailure("missing \(what)") }
        return element
    }

    func any(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Which of `secrets` the app's accessibility tree gives away.
    func exposed(_ secrets: [String]) -> [String] {
        let tree = app.debugDescription
        return secrets.filter { tree.contains($0) }
    }

    /// Labels in one reading each. An element that goes away meanwhile is left out, not a failure.
    func labels(of query: XCUIElementQuery) -> [String] {
        query.allElementsBoundByIndex.compactMap { try? $0.snapshot().label }
    }

    func poll(_ timeout: TimeInterval = 15, until condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if try condition() { return true }
            pause(0.4)
        } while Date() < deadline
        return false
    }

    func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    func seconds(_ body: () throws -> Void) rethrows -> TimeInterval {
        let start = Date()
        try body()
        return Date().timeIntervalSince(start)
    }

    // MARK: - Evidence

    func attachScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func attach(_ text: String, named name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// `release-tour.kdbx` (`TestFixtures/README.md`).
enum TourFixture {
    static let password = "testpassword123"
    static let hiddenEntry = "Hidden Bits"
    static let hiddenUsername = "secret-user-v3"
    static let secrets = ["hidden-pass-1", "secret-user-v3", "secret-user-v2", "hidden.example.com", "secret notes v3", "secret notes v2"]
    static let current = ["secret-user-v3", "hidden.example.com", "secret notes v3"]
    static let loginsInFileOrder = ["Zulu Login", "Mike Login", "Alpha Login"]
}
