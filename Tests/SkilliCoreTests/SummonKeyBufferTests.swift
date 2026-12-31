@testable import SkilliCore
import XCTest

final class SummonKeyBufferTests: XCTestCase {
    private typealias Buffer = SummonKeyBuffer<Int>
    private let start = ContinuousClock.now

    func testRapidTypingKeepsOverlappingPressesAndRepeatsInOrder() {
        var buffer = Buffer()
        buffer.beginCapture(at: start)
        let events: [(UInt16, Buffer.Input)] = [(0, .down), (1, .down), (0, .up), (1, .autoRepeat), (1, .up)]
        for (i, event) in events.enumerated() {
            XCTAssertEqual(buffer.onInput(event.1, code: event.0, at: start + .milliseconds(i), payload: i), .swallow)
        }
        guard case .wait = buffer.plan(panelVisible: false, panelKey: true, now: start),
              case .wait = buffer.plan(panelVisible: true, panelKey: false, now: start + .seconds(1)),
              case .deliverAndFinish(let entries) = buffer.plan(panelVisible: true, panelKey: true, now: start + .milliseconds(1500))
        else { return XCTFail("Delivery requires visibility and readiness") }
        XCTAssertEqual(entries.map(\.payload), Array(events.indices))
        XCTAssertEqual(entries.map(\.code), events.map(\.0))
        XCTAssertEqual(entries.map(\.input), events.map(\.1))
        XCTAssertEqual(entries.map(\.time), events.indices.map { start + .milliseconds($0) })
        XCTAssertFalse(buffer.isCapturing)
        XCTAssertEqual(buffer.count, 0)
        guard case .wait = buffer.interrupt() else { return XCTFail("Already delivered") }
    }

    func testHeldKeysAndSyntheticInputNeverChangeOwnership() {
        var buffer = Buffer()
        XCTAssertEqual(buffer.onInput(.down, code: 4, at: start, payload: 0), .pass)
        buffer.beginCapture(at: start)
        XCTAssertEqual(buffer.onInput(.autoRepeat, code: 4, at: start, payload: 1), .pass)
        XCTAssertEqual(buffer.onInput(.up, code: 4, at: start, payload: 2), .pass)
        XCTAssertEqual(buffer.onInput(.down, code: 4, at: start, payload: 3), .swallow)
        XCTAssertEqual(buffer.onInput(.flagsChanged, code: 4, at: start, payload: 4), .pass)
        for input in [Buffer.Input.down, .autoRepeat, .up] {
            XCTAssertEqual(buffer.onInput(input, code: 4, at: start, synthetic: true, payload: 5), .pass)
        }
        XCTAssertEqual(buffer.onInput(.up, code: 4, at: start, payload: 6), .swallow)
        XCTAssertEqual(buffer.count, 2)
    }

    func testDoubleSummonAndHideDropKeysIncludingTheirTails() {
        var buffer = Buffer()
        buffer.beginCapture(at: start)
        XCTAssertEqual(buffer.onInput(.down, code: 1, at: start, payload: 0), .swallow)
        buffer.cancel()
        buffer.cancel()
        XCTAssertFalse(buffer.isCapturing)
        XCTAssertEqual(buffer.onInput(.autoRepeat, code: 1, at: start, payload: 1), .swallow)
        XCTAssertEqual(buffer.onInput(.up, code: 1, at: start, payload: 2), .swallow)
        XCTAssertEqual(buffer.onInput(.down, code: 1, at: start, payload: 3), .pass)
        buffer.beginCapture(at: start)
        XCTAssertEqual(buffer.count, 0)
        XCTAssertEqual(buffer.onInput(.down, code: 1, at: start, payload: 4), .swallow)
        buffer.cancel()
        XCTAssertEqual(buffer.onInput(.down, code: 1, at: start, payload: 5), .pass)
    }

    func testBothDeadlinesRepostExactlyOnceAndReleaseOwnership() {
        for visible in [false, true] {
            var buffer = Buffer()
            buffer.beginCapture(at: start)
            let deadline = start + .seconds(visible ? 2 : 1)
            XCTAssertEqual(buffer.onInput(.down, code: 2, at: start, payload: 1), .swallow)
            buffer.beginCapture(at: deadline - .milliseconds(1))
            guard case .wait = buffer.plan(panelVisible: visible, panelKey: false, now: deadline - .nanoseconds(1)),
                  case .repostAndFinish(let entries) = buffer.plan(panelVisible: visible, panelKey: false, now: deadline),
                  case .wait = buffer.plan(panelVisible: true, panelKey: true, now: deadline)
            else { return XCTFail("Deadline moved or drained twice") }
            XCTAssertEqual(entries.map(\.payload), [1])
            XCTAssertEqual(buffer.onInput(.up, code: 2, at: deadline, payload: 2), .pass)
        }
    }

    func testMouseClickAndTapDisableReturnPendingKeys() {
        var buffer = Buffer()
        for _ in 0..<2 {
            buffer.beginCapture(at: start)
            XCTAssertEqual(buffer.onInput(.down, code: 1, at: start, payload: 1), .swallow)
            XCTAssertEqual(buffer.onInput(.up, code: 1, at: start, payload: 2), .swallow)
            guard case .repostAndFinish(let entries) = buffer.interrupt(),
                  case .wait = buffer.interrupt() else { return XCTFail("Interruption must win only once") }
            XCTAssertEqual(entries.map(\.payload), [1, 2])
        }
    }

    func testFullRingSpillsWithoutOverwritingEvenIfReady() {
        var buffer = Buffer(capacity: 3)
        buffer.beginCapture(at: start)
        for i in 0..<3 {
            XCTAssertEqual(buffer.onInput(.down, code: UInt16(i), at: start, payload: i), .swallow)
        }
        XCTAssertEqual(buffer.onInput(.down, code: 3, at: start, payload: 3), .pass)
        guard case .repostAndFinish(let entries) = buffer.plan(panelVisible: true, panelKey: true, now: start)
        else { return XCTFail("Full ring must spill") }
        XCTAssertEqual(entries.map(\.payload), [0, 1, 2])
    }

    func testOnlyTheReturnedPlanRetainsDrainedPayloads() {
        final class Token: Sendable {}
        var buffer = SummonKeyBuffer<Token>(capacity: 2)
        weak var observed: Token?
        for cancel in [true, false] {
            buffer.beginCapture(at: start)
            do {
                let token = Token()
                observed = token
                XCTAssertEqual(buffer.onInput(.down, code: 0, at: start, payload: token), .swallow)
            }
            XCTAssertNotNil(observed)
            if cancel {
                buffer.cancel()
            } else {
                let plan = buffer.interrupt()
                withExtendedLifetime(plan) { XCTAssertNotNil(observed) }
            }
            XCTAssertNil(observed)
        }
    }

    func testDeterministicSimulationAgainstUnboundedQueue() {
        var seed: UInt64 = 169
        func next(_ limit: UInt64) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % limit)
        }
        var buffer = Buffer(capacity: 17)
        var token = 0
        for cycle in 0..<5000 {
            let time = start + .seconds(cycle * 3)
            buffer.beginCapture(at: time)
            var held: Set<UInt16> = []
            var expected: [Int] = []
            for _ in 0..<next(80) {
                token += 1
                let code = UInt16(next(6))
                let input = [Buffer.Input.down, .autoRepeat, .up, .flagsChanged][next(4)]
                let synthetic = next(9) == 0
                let take = !synthetic && (input == .down || input != .flagsChanged && held.contains(code))
                if take {
                    expected.append(token)
                    if input == .up { held.remove(code) } else { held.insert(code) }
                }
                let verdict = buffer.onInput(input, code: code, at: time, synthetic: synthetic, payload: token)
                XCTAssertEqual(verdict, take ? .swallow : .pass)
                if expected.count == 17 { break }
            }
            let ready = next(2) == 1
            let plan = buffer.plan(panelVisible: ready, panelKey: ready, now: ready ? time : time + .seconds(1))
            switch plan {
            case .deliverAndFinish(let entries):
                XCTAssertTrue(ready && expected.count < 17)
                XCTAssertEqual(entries.map(\.payload), expected)
            case .repostAndFinish(let entries):
                XCTAssertTrue(!ready || expected.count == 17)
                XCTAssertEqual(entries.map(\.payload), expected)
            case .wait: XCTFail("Capture did not end")
            }
            XCTAssertEqual(buffer.count, 0)
        }
    }
}
