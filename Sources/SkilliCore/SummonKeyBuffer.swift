/// Between a launcher shortcut and its field editor being ready. All time
/// comes from the caller. Keep one value in the tap's routing lock, and
/// execute the returned plans *after* leaving that lock.
public struct SummonKeyBuffer<Payload: Sendable>: Sendable {
    public enum Input: Sendable { case down, autoRepeat, up, flagsChanged }
    public enum Verdict: Sendable { case pass, swallow }

    public struct Entry: Sendable {
        public let payload: Payload
        public let code: UInt16
        public let input: Input
        public let time: ContinuousClock.Instant
    }

    public enum Plan: Sendable {
        case wait
        case deliverAndFinish([Entry])
        case repostAndFinish([Entry])
    }

    private var slots: [Entry?]
    private var head = 0
    private var start: ContinuousClock.Instant?
    private var owned: Set<UInt16> = []
    private var cancelled: Set<UInt16> = []
    public private(set) var count = 0
    public var isCapturing: Bool { start != nil }

    public init(capacity: Int = 256) {
        precondition(capacity > 0)
        slots = Array(repeating: nil, count: capacity)
    }

    public mutating func beginCapture(at now: ContinuousClock.Instant) {
        guard start == nil else { return }
        start = now
    }

    /// Ownership starts only on a fresh down *during* capture. Thus even a
    /// key already held when the tap was installed keeps its original owner.
    /// Call plan after each swallow so a full ring spills immediately.
    public mutating func onInput(_ input: Input, code: UInt16, at now: ContinuousClock.Instant,
                                 synthetic: Bool = false, payload: @autoclosure () -> Payload) -> Verdict {
        guard !synthetic, input != .flagsChanged else { return .pass }
        if input == .down {
            cancelled.remove(code)
        } else if cancelled.contains(code) {
            if input == .up { cancelled.remove(code) }
            return .swallow
        }
        guard isCapturing, count < slots.count else { return .pass }
        switch input {
        case .down: owned.insert(code)
        case .autoRepeat: guard owned.contains(code) else { return .pass }
        case .up: guard owned.remove(code) != nil else { return .pass }
        case .flagsChanged: return .pass
        }
        slots[(head + count) % slots.count] = Entry(payload: payload(), code: code, input: input, time: now)
        count += 1
        return .swallow
    }

    public mutating func plan(panelVisible: Bool, panelKey: Bool, now: ContinuousClock.Instant) -> Plan {
        guard let start else { return .wait }
        if count == slots.count || now - start >= .seconds(panelVisible ? 2 : 1) {
            return interrupt()
        }
        guard panelVisible && panelKey else { return .wait }
        return .deliverAndFinish(drain())
    }

    /// Outside click, tap disabled or shutdown. Outstanding releases now
    /// belong to the system again, as their downs are being returned.
    public mutating func interrupt() -> Plan {
        guard isCapturing else { return .wait }
        return .repostAndFinish(drain())
    }

    /// An intentional second summon or close must not type into the app
    /// behind the launcher. Consume the tails of discarded presses as well.
    public mutating func cancel() {
        cancelled.formUnion(owned)
        _ = drain()
    }

    private mutating func drain() -> [Entry] {
        var entries: [Entry] = []
        entries.reserveCapacity(count)
        while count > 0 {
            entries.append(slots[head]!)
            slots[head] = nil
            head = (head + 1) % slots.count
            count -= 1
        }
        start = nil
        owned.removeAll(keepingCapacity: true)
        return entries
    }
}
