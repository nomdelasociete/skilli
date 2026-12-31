@testable import SkilliCore
import XCTest

final class TapRoutingTests: XCTestCase {
    private enum Action: Hashable, Sendable { case launcher, other }
    private typealias Router = TapRouting<Action, Int>
    private let start = ContinuousClock.now
    private let trigger: UInt16 = 80, space: UInt16 = 49, enter: UInt16 = 36

    private func makeRouter() throws -> Router {
        var engine = Router.Engine()
        try engine.bind([Chord(.named(.space), .hyper)], label: "Launcher", to: .launcher)
        try engine.bind([Chord(.character("a"), .hyper), Chord(.character("z"))], label: "Chain", to: .other)
        return Router(engine: engine, triggers: [trigger],
                      keys: [space: .named(.space), enter: .named(.return), 0: .character("a"), 6: .character("z"), 53: .named(.escape)],
                      toggle: .launcher, opens: { $0 == .launcher })
    }

    private func key(_ token: Int, _ code: UInt16 = 0, _ input: Router.Buffer.Input = .down,
                     _ modifiers: Modifiers = []) -> Router.Stroke {
        Router.Stroke(token, at: start, code: code, input: input, modifiers: modifiers)
    }

    private func ticket(_ effect: Router.Effect) throws -> Router.Ticket {
        guard case .consult(let ticket) = effect else { throw Failure.unexpected }
        return ticket
    }

    private enum Failure: Error { case unexpected }

    @discardableResult
    private func checkPost(_ effect: Router.Effect, _ expected: [Int], proxy: Bool = false,
                           file: StaticString = #filePath, line: UInt = #line) throws -> UInt32 {
        guard case .post(let outputs, let marker) = effect else { throw Failure.unexpected }
        let actual: [Int] = try outputs.map {
            guard case .key(let token, _) = $0 else { throw Failure.unexpected }
            return token
        }
        XCTAssertEqual(actual, expected, file: file, line: line)
        XCTAssertEqual(marker == nil, proxy, file: file, line: line)
        return marker ?? 0
    }

    private func summon(_ router: inout Router) throws -> Router.Transition {
        let action = router.receive(key(100, space, .down, .hyper))
        _ = router.receive(key(101, space, .up))
        guard case .binding(.fire(.launcher), let change?, _) = action else { throw Failure.unexpected }
        return change
    }

    func testTimeoutWinsBeforeClaimAndLateMainBlockCannotDuplicate() throws {
        var router = try makeRouter()
        router.card = .interactive
        let first = try ticket(router.receive(key(1)))
        _ = router.receive(key(2, 0, .up))
        _ = router.receive(key(3, 6))
        guard case .none = router.expire(first, now: start + .milliseconds(249)) else { return XCTFail() }
        XCTAssertNil(router.claim(first, now: first.deadline))
        let marker = try checkPost(router.expire(first, now: first.deadline), [1, 2, 3])
        XCTAssertNil(router.claim(first, now: start))
        XCTAssertTrue(router.complete(first, took: true, now: first.deadline).isEmpty)
        XCTAssertEqual(router.replaying, marker)
    }

    func testClaimWinsAndStalledMainCannotKeepFollowers() throws {
        var router = try makeRouter()
        router.snippetReturn = true
        let first = try ticket(router.receive(key(1, enter)))
        XCTAssertEqual(router.claim(first, now: start)?.key.payload, 1)
        XCTAssertNil(router.claim(first, now: start))
        _ = router.receive(key(2, enter, .up))
        _ = router.receive(key(3))
        try checkPost(router.expire(first, now: first.deadline), [3])
        XCTAssertTrue(router.complete(first, took: true, now: first.deadline).isEmpty)
    }

    func testOnlyLauncherGetsOneSecondForSlowFirstDraw() throws {
        for live in [false, true] {
            var router = try makeRouter()
            _ = try summon(&router)
            router.windowChanged(42, generation: 1)
            if live { _ = router.plan(1, ready: true, now: start) }
            let decision = router.receive(key(1))
            let first = try ticket(live ? decision : router.plan(1, ready: true, now: start))
            XCTAssertEqual(first.deadline, start + .seconds(1))
            guard case .none = router.expire(first, now: start + .milliseconds(250)) else { return XCTFail() }
            XCTAssertNotNil(router.claim(first, now: start + .milliseconds(999)))
        }
        var router = try makeRouter()
        router.card = .interactive
        let first = try ticket(router.receive(key(1)))
        XCTAssertEqual(first.deadline, start + .milliseconds(250))
    }

    func testDeclineAfterInterruptReplaysOnceWithItsSwallowedRelease() throws {
        for releaseBeforeInterrupt in [false, true] {
            var router = try makeRouter()
            router.snippetReturn = true
            let first = try ticket(router.receive(key(1, enter)))
            XCTAssertNotNil(router.claim(first, now: start))
            if releaseBeforeInterrupt { _ = router.receive(key(2, enter, .up)) }
            guard case .none = router.interrupt(inCallback: true) else { return XCTFail() }
            if !releaseBeforeInterrupt {
                guard case .none = router.receive(key(2, enter, .up)) else { return XCTFail() }
            }
            let result = router.complete(first, took: false, now: first.deadline)
            let marker = try checkPost(XCTUnwrap(result.first), [1, 2])
            XCTAssertTrue(router.complete(first, took: false, now: first.deadline).isEmpty)
            XCTAssertTrue(router.acknowledge(marker, now: first.deadline).isEmpty)
        }
    }

    func testLateDeclineWaitsForOutstandingReplayBeforeReturningPress() throws {
        var router = try makeRouter()
        router.recording = true
        let first = try ticket(router.receive(key(1)))
        XCTAssertNotNil(router.claim(first, now: start))
        _ = router.receive(key(2, 6))
        let marker = try checkPost(router.expire(first, now: first.deadline), [2])
        XCTAssertTrue(router.complete(first, took: false, now: first.deadline).isEmpty)
        XCTAssertEqual(router.replaying, marker)
        _ = router.receive(key(3, 0, .up))
        let down = try checkPost(XCTUnwrap(router.acknowledge(marker, now: start).first), [1])
        let up = try checkPost(XCTUnwrap(router.acknowledge(down, now: start).first), [3])
        XCTAssertTrue(router.acknowledge(up, now: start).isEmpty)
    }

    func testLateDeclineCannotTakeSameKeyFromNewerClaim() throws {
        var router = try makeRouter()
        router.recording = true
        let first = try ticket(router.receive(key(1)))
        XCTAssertNotNil(router.claim(first, now: start))
        _ = router.interrupt(inCallback: false)
        _ = router.receive(key(2, 0, .up))
        let next = try ticket(router.receive(key(3)))
        XCTAssertNotNil(router.claim(next, now: start))
        XCTAssertTrue(router.complete(first, took: false, now: start).isEmpty)
        let marker = try checkPost(XCTUnwrap(router.complete(next, took: true, now: start).first), [1, 2])
        _ = router.acknowledge(marker, now: start)
        guard case .none = router.receive(key(4, 0, .up)) else { return XCTFail() }
    }

    func testExpiredConsultPreservesHyperAcrossQueuedTriggerEdges() throws {
        var router = try makeRouter()
        router.card = .interactive
        _ = router.receive(key(1, trigger))
        let first = try ticket(router.receive(key(2, 6)))
        _ = router.receive(key(3, trigger, .up))
        _ = router.receive(key(4))
        _ = router.receive(key(5, trigger))
        _ = router.receive(key(6, 6))
        _ = router.receive(key(7, trigger, .up))
        let replay = router.expire(first, now: first.deadline)
        try checkPost(replay, [2, 4, 6])
        guard case .post(let keys, _) = replay, keys.count == 3,
              case .key(2, true) = keys[0], case .key(4, false) = keys[1], case .key(6, true) = keys[2]
        else { return XCTFail() }
        XCTAssertFalse(router.hyper.isHeld)
    }

    func testBufferedHyperSurvivesTriggerReleaseAndLateDecline() throws {
        var router = try makeRouter()
        _ = try summon(&router)
        _ = router.receive(key(1, trigger))
        _ = router.receive(key(2, 6))
        _ = router.receive(key(3, trigger, .up))
        router.windowChanged(42, generation: 1)
        let first = try ticket(router.plan(1, ready: true, now: start))
        XCTAssertNotNil(router.claim(first, now: start))
        _ = router.expire(first, now: first.deadline)
        let result = router.complete(first, took: false, now: first.deadline)
        guard case .post(let items, let marker?) = result.first, case .key(2, true) = items.first else { return XCTFail() }
        _ = router.acknowledge(marker, now: start)
        guard case .pass = router.receive(key(4, 6, .up)) else { return XCTFail() }
    }

    func testClickUsesProxyAndDisableUsesMarker() throws {
        for click in [false, true] {
            var router = try makeRouter()
            router.snippetReturn = true
            let first = try ticket(router.receive(key(1, enter)))
            _ = router.receive(key(2, enter, .up))
            try checkPost(router.interrupt(inCallback: click), [1, 2], proxy: click)
            XCTAssertNil(router.claim(first, now: start))
            guard case .none = router.expire(first, now: first.deadline) else { return XCTFail() }
        }
    }

    func testPassAfterConsultKeepsDownBeforeUpAndLaterTyping() throws {
        var router = try makeRouter()
        router.card = .interactive
        let first = try ticket(router.receive(key(1)))
        XCTAssertNotNil(router.claim(first, now: start))
        router.card = .hidden
        let effects = router.complete(first, took: false, now: start)
        let down = try checkPost(XCTUnwrap(effects.last), [1])
        _ = router.receive(key(2, 0, .up))
        _ = router.receive(key(3, 6))
        XCTAssertTrue(router.acknowledge(down &+ 1, now: start).isEmpty)
        let up = try checkPost(XCTUnwrap(router.acknowledge(down, now: start).last), [2])
        XCTAssertTrue(router.acknowledge(down, now: start, timeout: true).isEmpty)
        let next = try checkPost(XCTUnwrap(router.acknowledge(up, now: start).last), [3])
        XCTAssertTrue(router.acknowledge(next, now: start).isEmpty)
        XCTAssertNil(router.replaying)
    }

    func testMissingReplayMarkerAndStaleExpiryCannotLockKeyboard() throws {
        var router = try makeRouter()
        router.snippetReturn = true
        let first = try ticket(router.receive(key(1, enter)))
        let marker = try checkPost(router.expire(first, now: first.deadline), [1])
        _ = router.receive(key(2, enter, .up))
        let final = try checkPost(XCTUnwrap(router.acknowledge(marker, now: start, timeout: true).first), [2])
        _ = router.acknowledge(final, now: start, timeout: true)
        XCTAssertNil(router.replaying)
        guard case .pass = router.receive(key(3)) else { return XCTFail() }
    }

    func testEscapeClosesBeforeLiveTextAndOnlyItsOwnReleaseIsSwallowed() throws {
        var router = try makeRouter()
        _ = try summon(&router)
        router.windowChanged(42, generation: 1)
        _ = router.plan(1, ready: true, now: start)
        let escape = try ticket(router.receive(key(1, 53)))
        XCTAssertNotNil(router.claim(escape, now: start))
        _ = router.receive(key(2, 53, .up))
        _ = router.receive(key(3))
        router.windowChanged(nil, generation: 1)
        let effects = router.complete(escape, took: true, now: start)
        let marker = try checkPost(XCTUnwrap(effects.last), [3])
        XCTAssertTrue(router.acknowledge(marker, now: start).isEmpty)
        guard case .pass = router.receive(key(4, 0, .up)) else { return XCTFail() }
    }

    func testOverflowSpillsThroughProxyAndInvalidatesHead() throws {
        var router = try makeRouter()
        router.recording = true
        let first = try ticket(router.receive(key(0)))
        for token in 1..<256 {
            guard case .none = router.receive(key(token, 0, .autoRepeat)) else { return XCTFail() }
        }
        try checkPost(router.receive(key(256, 0, .up)), Array(0...256), proxy: true)
        XCTAssertNil(router.claim(first, now: start))
        XCTAssertNil(router.replaying)
    }

    func testClickDuringReplayKeepsTheNextBatchBehindItsMarker() throws {
        var router = try makeRouter()
        router.card = .interactive
        let first = try ticket(router.receive(key(1)))
        let marker = try checkPost(router.expire(first, now: first.deadline), [1])
        _ = router.receive(key(2, 0, .up))
        guard case .pass = router.receive(key(3, 56, .flagsChanged)),
              case .none = router.interrupt(inCallback: true) else { return XCTFail() }
        _ = router.receive(key(4))
        let next = try checkPost(XCTUnwrap(router.acknowledge(marker, now: start).first), [2, 4])
        XCTAssertTrue(router.acknowledge(next, now: start).isEmpty)
        XCTAssertNil(router.replaying)
    }

    func testDeferredTriggerReleaseCannotLeaveHyperHeldAfterTimeout() throws {
        var router = try makeRouter()
        router.card = .interactive
        _ = router.receive(key(1, trigger))
        let first = try ticket(router.receive(key(2, 6)))
        _ = router.receive(key(3, trigger, .up))
        let marker = try checkPost(router.expire(first, now: first.deadline), [2])
        XCTAssertFalse(router.hyper.isHeld)
        _ = router.acknowledge(marker, now: start)
        router.card = .hidden
        guard case .pass(false, _) = router.receive(key(4)) else { return XCTFail() }
    }

    func testReturnClosesDuringBatchOnlyUnconsumedPressesReplay() throws {
        var router = try makeRouter()
        XCTAssertEqual(try summon(&router), .open(1))
        _ = router.receive(key(1, enter))
        _ = router.receive(key(2, enter, .up))
        _ = router.receive(key(3))
        _ = router.receive(key(4, 0, .up))
        router.windowChanged(12, generation: 1)
        let first = try ticket(router.plan(1, ready: true, now: start))
        XCTAssertEqual(router.claim(first, now: start)?.key.payload, 1)
        _ = router.receive(key(5, 6))
        router.windowChanged(nil, generation: 1)
        let effects = router.complete(first, took: true, now: start)
        let marker = try checkPost(XCTUnwrap(effects.first), [3, 4, 5])
        _ = router.acknowledge(marker, now: start)
        guard case .pass = router.receive(key(6, 6, .up)) else { return XCTFail() }
    }

    func testLiveDeliveryDeclinedAndBufferedDeliveryDeclined() throws {
        for live in [false, true] {
            var router = try makeRouter()
            _ = try summon(&router)
            router.windowChanged(42, generation: 1)
            if live { _ = router.plan(1, ready: true, now: start) }
            let decision = router.receive(key(1))
            _ = router.receive(key(2, 0, .up))
            _ = router.receive(key(3, 6))
            let first = try ticket(live ? decision : router.plan(1, ready: true, now: start))
            XCTAssertNotNil(router.claim(first, now: start))
            router.windowChanged(nil, generation: 1)
            let marker = try checkPost(XCTUnwrap(router.complete(first, took: false, now: start).first), [1, 2, 3])
            _ = router.acknowledge(marker, now: start)
            guard case .pass = router.receive(key(4, 6, .up)) else { return XCTFail() }
        }
    }

    func testTripleSummonStaleHideCannotTakeThirdCapture() throws {
        var router = try makeRouter()
        XCTAssertEqual(try summon(&router), .open(1))
        router.windowChanged(42, generation: 1)
        _ = router.receive(key(1))
        XCTAssertEqual(try summon(&router), .close(2))
        XCTAssertEqual(try summon(&router), .open(3))
        router.windowChanged(nil, generation: 2)
        _ = router.receive(key(2, 6))
        guard case .none = router.plan(1, ready: false, now: start + .seconds(5)) else { return XCTFail() }
        XCTAssertTrue(router.capturing)
        router.windowChanged(42, generation: 3)
        let third = try ticket(router.plan(3, ready: true, now: start))
        XCTAssertEqual(router.claim(third, now: start)?.key.payload, 2)
        XCTAssertTrue(router.complete(third, took: true, now: start).isEmpty)
        guard case .none = router.receive(key(3, 0, .up)) else { return XCTFail() }
    }

    func testHyperTapEscapeIsPartOfReleaseAndCancellingChainSuppressesIt() throws {
        var router = try makeRouter()
        _ = router.receive(key(1, trigger))
        guard case .trigger(false, true, false, true) = router.receive(key(2, trigger, .up)),
              case .pass = router.receive(key(3)) else { return XCTFail() }
        router.tapSendsEscape = false
        _ = router.receive(key(4, trigger))
        guard case .trigger(false, true, false, false) = router.receive(key(5, trigger, .up)) else { return XCTFail() }
        router.tapSendsEscape = true
        _ = router.receive(key(6, 0, .down, .hyper))
        _ = router.receive(key(7, trigger))
        guard case .trigger(false, true, true, false) = router.receive(key(8, trigger, .up)) else { return XCTFail() }
        XCTAssertFalse(router.engine.isPending)
    }

    func testPassiveCardsDoNotConsultOrdinaryTyping() throws {
        var router = try makeRouter()
        router.card = .note
        guard case .pass = router.receive(key(1)), case .pass = router.receive(key(2, 6, .down, .command))
        else { return XCTFail() }
        let escape = try ticket(router.receive(key(3, 53)))
        XCTAssertNotNil(router.claim(escape, now: start))
        _ = router.complete(escape, took: true, now: start)
        router.card = .undo
        guard case .pass = router.receive(key(4)) else { return XCTFail() }
        _ = try ticket(router.receive(key(5, 6, .down, .command)))
    }

    func testStopInvalidatesClaimAndDoesNotMutateReplacementQueue() throws {
        var router = try makeRouter()
        router.recording = true
        let old = try ticket(router.receive(key(1)))
        XCTAssertNotNil(router.claim(old, now: start))
        _ = router.receive(key(2, 6))
        try checkPost(router.stop(), [2], proxy: true)
        let fresh = try ticket(router.receive(key(3)))
        XCTAssertNotEqual(fresh.installation, old.installation)
        XCTAssertTrue(router.complete(old, took: false, now: start).isEmpty)
        guard case .none = router.expire(old, now: old.deadline) else { return XCTFail() }
        XCTAssertEqual(router.claim(fresh, now: start)?.key.payload, 3)
    }

    func testRecorderDeclinesPressAndReleaseFollowsIt() throws {
        var router = try makeRouter()
        router.recording = true
        let first = try ticket(router.receive(key(1)))
        guard case .record = router.claim(first, now: start)?.request else { return XCTFail() }
        let down = try checkPost(XCTUnwrap(router.complete(first, took: false, now: start).first), [1])
        _ = router.acknowledge(down, now: start)
        guard case .pass = router.receive(key(2, 0, .up)) else { return XCTFail() }
    }
}
