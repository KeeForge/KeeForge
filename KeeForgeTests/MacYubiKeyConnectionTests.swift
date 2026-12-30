#if os(macOS)
import Synchronization
import XCTest
import YubiKit
@testable import KeeForge

/// `MacYubiKeyConnection` through YubiKit's OTP protocol, against an emulated
/// key that checks every report the way the firmware does.
final class MacYubiKeyConnectionTests: XCTestCase {
    /// A 32-byte KDF salt PKCS#7-padded to 64 bytes, as `ChallengeResponseKey` builds it.
    private let challenge = Data((0..<32).map { UInt8($0 * 7 & 0xFF) } + [UInt8](repeating: 32, count: 32))

    private func connection(to key: EmulatedOTPKey) -> MacYubiKeyConnection {
        MacYubiKeyConnection(isConnected: { key.isConnected }, openConnection: { key })
    }

    private func assertError(
        _ expected: HardwareKeyError,
        slot: HardwareKeyConfiguration.Slot = .two,
        from key: EmulatedOTPKey,
        line: UInt = #line
    ) async {
        do {
            _ = try await connection(to: key).response(to: challenge, slot: slot)
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? HardwareKeyError, expected, line: line)
        }
        XCTAssertTrue(key.isClosed, "A failed request closes the connection", line: line)
    }

    func testSlotTwoAnswersItsHMACAndTheConnectionCloses() async throws {
        let key = EmulatedOTPKey(slots: [.two: YubiKeyEmulator.fixtureSecret])

        let response = try await connection(to: key).response(to: challenge, slot: .two)

        XCTAssertEqual(response, YubiKeyEmulator.response(to: challenge))
        XCTAssertEqual(key.receivedCommand, 0x38)
        XCTAssertTrue(key.isClosed)
    }

    func testSlotOneUsesItsOwnCommand() async throws {
        let key = EmulatedOTPKey(slots: [.one: Data("other".utf8)])

        let response = try await connection(to: key).response(to: challenge, slot: .one)

        XCTAssertEqual(key.receivedCommand, 0x30)
        XCTAssertEqual(response, YubiKeyEmulator.response(to: challenge, secret: Data("other".utf8)))
    }

    func testTouchIsWaitedFor() async throws {
        let key = EmulatedOTPKey(slots: [.two: YubiKeyEmulator.fixtureSecret], touchPolls: 3)

        let response = try await connection(to: key).response(to: challenge, slot: .two)

        XCTAssertEqual(response, YubiKeyEmulator.response(to: challenge))
    }

    func testFailuresMapToWhatTheUnlockPageExplains() async {
        await assertError(.slotNotConfigured, from: EmulatedOTPKey(slots: [.one: YubiKeyEmulator.fixtureSecret]))
        await assertError(.timedOut, from: EmulatedOTPKey(
            slots: [.two: YubiKeyEmulator.fixtureSecret], touchPolls: 2, touchIsMissed: true
        ))
        await assertError(.communicationFailed, from: EmulatedOTPKey(
            slots: [.two: YubiKeyEmulator.fixtureSecret], corruptsResponse: true
        ))
        await assertError(.timedOut, from: EmulatedOTPKey(slots: [:], staysBusy: true))
        await assertError(.disconnected, from: EmulatedOTPKey(slots: [:], failure: .connectionLost))
    }

    func testAnyReadFailureOfAnUnpluggedKeyIsADisconnect() async {
        await assertError(.disconnected, from: EmulatedOTPKey(slots: [:], failure: .receiveFailed(nil), isConnected: false))
        await assertError(.communicationFailed, from: EmulatedOTPKey(slots: [:], failure: .receiveFailed(nil)))
    }

    func testASecondRequestIsRefusedAndCancelStopsTheKeyWaiting() async throws {
        let key = EmulatedOTPKey(slots: [.two: YubiKeyEmulator.fixtureSecret], touchPolls: .max)
        let connection = connection(to: key)
        let challenge = challenge
        let waiting = Task { try await connection.response(to: challenge, slot: .two) }
        while key.isWaitingForTouch == false { try await Task.sleep(for: .milliseconds(5)) }

        do {
            _ = try await connection.response(to: challenge, slot: .two)
            XCTFail("A second request while one runs must fail")
        } catch {
            XCTAssertEqual(error as? HardwareKeyError, .communicationFailed)
        }
        let busyStatuses = await connection.slotStatuses()
        XCTAssertNil(busyStatuses, "No status read while a challenge waits for a touch")

        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("A cancelled request must not answer")
        } catch {
            XCTAssertEqual(error as? HardwareKeyError, .cancelled)
        }
        XCTAssertTrue(key.wasResetWhileOpen, "Cancelling stops the key waiting before the connection closes")
        let freedStatuses = await connection.slotStatuses()
        XCTAssertEqual(freedStatuses, [.one: .notSetUp, .two: .setUp(needsTouch: true)])
    }

    /// The status report: a reserved byte, firmware major/minor/build,
    /// programming sequence, then the touch level (little-endian).
    func testSlotStatusesComeFromTheTouchLevelFlags() async {
        func statuses(_ report: [UInt8]) async -> [HardwareKeyConfiguration.Slot: MacYubiKeyConnection.SlotStatus]? {
            await connection(to: EmulatedOTPKey(slots: [:], status: report)).slotStatuses()
        }
        // Slot 1 set up without touch, slot 2 set up with touch.
        let both = await statuses([0, 5, 4, 3, 7, 0x0B, 0, 0])
        XCTAssertEqual(both, [.one: .setUp(needsTouch: false), .two: .setUp(needsTouch: true)])
        let onlyTwo = await statuses([0, 5, 4, 3, 7, 0x02, 0, 0])
        XCTAssertEqual(onlyTwo, [.one: .notSetUp, .two: .setUp(needsTouch: false)])
        // Firmware before 3 doesn't report touch, and before 2.1 no slots.
        let firmware2 = await statuses([0, 2, 2, 0, 1, 0x0F, 0, 0])
        XCTAssertEqual(firmware2, [.one: .setUp(needsTouch: false), .two: .setUp(needsTouch: false)])
        let firmware20 = await statuses([0, 2, 0, 5, 1, 0x03, 0, 0])
        XCTAssertEqual(firmware20, [:])
    }

    func testNoStatusWithoutAKey() async {
        let connection = MacYubiKeyConnection(
            isConnected: { false },
            openConnection: { throw HardwareKeyError.notConnected }
        )

        let statuses = await connection.slotStatuses()

        XCTAssertNil(statuses)
    }
}

/// A YubiKey's OTP interface as the host sees it: it takes 8-byte reports
/// flagged `seq | 0x80`, checks the frame CRC, and answers with
/// `0x40 | seq` reports carrying the HMAC and its complemented CRC.
private final class EmulatedOTPKey: OTPConnection {
    private enum Phase {
        case idle
        case touch(remaining: Int)
        case responding([[UInt8]])
    }

    private struct State {
        var frame = [UInt8](repeating: 0, count: 70)
        var phase = Phase.idle
        var pendingResponse: [[UInt8]] = []
        var receivedCommand: UInt8?
        var wasResetWhileOpen = false
        var isClosed = false
    }

    let isConnected: Bool
    private let slots: [HardwareKeyConfiguration.Slot: Data]
    private let touchPolls: Int
    private let touchIsMissed: Bool
    private let corruptsResponse: Bool
    private let staysBusy: Bool
    private let failure: OTPConnectionError?
    private let status: [UInt8]
    private let state = Mutex(State())

    init(
        slots: [HardwareKeyConfiguration.Slot: Data],
        touchPolls: Int = 0,
        touchIsMissed: Bool = false,
        corruptsResponse: Bool = false,
        staysBusy: Bool = false,
        failure: OTPConnectionError? = nil,
        isConnected: Bool = true,
        status: [UInt8]? = nil
    ) {
        self.slots = slots
        self.touchPolls = touchPolls
        self.touchIsMissed = touchIsMissed
        self.corruptsResponse = corruptsResponse
        self.staysBusy = staysBusy
        self.failure = failure
        self.isConnected = isConnected
        // Firmware 5.4.3 with each configured slot flagged valid, and touch
        // flagged when this key waits for one.
        var touchLevel: UInt8 = 0
        if slots[.one] != nil { touchLevel |= touchPolls > 0 ? 0x05 : 0x01 }
        if slots[.two] != nil { touchLevel |= touchPolls > 0 ? 0x0A : 0x02 }
        self.status = status ?? [0, 5, 4, 3, 1, touchLevel, 0, 0]
    }

    required convenience init() async throws(OTPConnectionError) { self.init(slots: [:]) }
    static func makeConnection() async throws(OTPConnectionError) -> Self { try await Self() }

    var receivedCommand: UInt8? { state.withLock { $0.receivedCommand } }
    var wasResetWhileOpen: Bool { state.withLock { $0.wasResetWhileOpen } }
    var isClosed: Bool { state.withLock { $0.isClosed } }
    var isWaitingForTouch: Bool {
        state.withLock { if case .touch = $0.phase { true } else { false } }
    }

    func close(error: Error?) async { state.withLock { $0.isClosed = true } }
    func waitUntilClosed() async -> Error? { nil }

    func receive() async throws(OTPConnectionError) -> Data {
        if let failure { throw failure }
        if staysBusy { return Data(status.dropLast() + [0x80]) }
        return Data(state.withLock { nextReport(&$0) })
    }

    private func nextReport(_ state: inout State) -> [UInt8] {
        switch state.phase {
        case .idle:
            return status
        case .touch(let remaining):
            if remaining <= 0 {
                state.phase = touchIsMissed ? .idle : .responding(state.pendingResponse)
                return nextReport(&state)
            }
            state.phase = .touch(remaining: remaining == .max ? remaining : remaining - 1)
            return [0, 0, 0, 0, 0, 0, 0, 0x20 | 15]
        case .responding(var reports):
            guard reports.isEmpty == false else { return [0, 0, 0, 0, 0, 0, 0, 0x40] }
            let report = reports.removeFirst()
            state.phase = .responding(reports)
            return report
        }
    }

    func send(_ report: Data) async throws(OTPConnectionError) {
        if let failure { throw failure }
        let report = Array(report)
        XCTAssertEqual(report.count, 8)
        state.withLock { state in
            // An out-of-range sequence number resets the key's read state.
            if report[7] == 0xFF {
                if state.isClosed == false { state.wasResetWhileOpen = true }
                state.phase = .idle
                return
            }
            XCTAssertEqual(report[7] & 0x80, 0x80)
            let sequence = Int(report[7] & 0x1F)
            if sequence == 0 { state.frame = [UInt8](repeating: 0, count: 70) }
            state.frame.replaceSubrange((sequence * 7)..<(sequence * 7 + 7), with: report[0..<7])
            if sequence == 9 { process(&state) }
        }
    }

    private func process(_ state: inout State) {
        let payload = Array(state.frame[0..<64])
        let command = state.frame[64]
        state.receivedCommand = command
        let crc = UInt16(state.frame[65]) | UInt16(state.frame[66]) << 8
        XCTAssertEqual(crc, Self.crc16(payload), "Frame CRC")
        let slot: HardwareKeyConfiguration.Slot? = switch command {
        case 0x30: .one
        case 0x38: .two
        default: nil
        }
        guard let slot, let secret = slots[slot] else {
            state.phase = .idle
            return
        }
        var bytes = [UInt8](YubiKeyEmulator.response(to: Data(payload), secret: secret))
        let responseCRC = ~Self.crc16(bytes)
        bytes += [UInt8(responseCRC & 0xFF), UInt8(responseCRC >> 8)]
        if corruptsResponse { bytes[0] ^= 0xFF }
        bytes += [UInt8](repeating: 0, count: 28 - bytes.count)
        state.pendingResponse = (0..<4).map { index in
            Array(bytes[(index * 7)..<(index * 7 + 7)]) + [0x40 | UInt8(index)]
        }
        state.phase = touchPolls > 0 ? .touch(remaining: touchPolls) : .responding(state.pendingResponse)
    }

    /// CRC-16, reflected 0x8408, initial 0xFFFF, as the OTP application computes it.
    private static func crc16(_ bytes: [UInt8]) -> UInt16 {
        bytes.reduce(0xFFFF) { crc, byte in
            (0..<8).reduce(crc ^ UInt16(byte)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0x8408 : value >> 1 }
        }
    }
}
#endif
