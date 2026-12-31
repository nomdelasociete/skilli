public enum TapCard: Sendable { case hidden, note, undo, interactive }

/// Pure keyboard routing. The caller serializes transitions, then runs their
/// effects outside the lock. A payload is a copied event in the app, an
/// opaque token in tests. No key layout or UI lookup happens here.
public struct TapRouting<Action: Hashable & Sendable, Payload: Sendable>: Sendable {
    public typealias Buffer = SummonKeyBuffer<Stroke>
    public typealias Engine = BindingEngine<Action>
    public typealias Instant = ContinuousClock.Instant

    public struct Stroke: Sendable {
        public let payload: Payload
        public let time: Instant
        public let code: UInt16
        public let input: Buffer.Input
        public let modifiers: Modifiers

        public init(_ payload: Payload, at time: Instant, code: UInt16, input: Buffer.Input, modifiers: Modifiers = []) {
            self.payload = payload
            self.time = time
            self.code = code
            self.input = input
            self.modifiers = modifiers
        }

        // The physical trigger may have been released by the time the
        // editor declines this event. Only unrouted followers have no snapshot.
        fileprivate var replayHyper: Bool?
        fileprivate var output: Output { .key(payload, hyper: replayHyper ?? false) }
    }

    public enum Request: Sendable {
        case ai(Key?, Modifiers)
        case snippet
        case record(hyper: Bool)
        case launcher
    }
    public struct Ticket: Sendable, Hashable {
        public let installation: UInt64
        public let serial: UInt32
        public let deadline: Instant
    }
    public struct Claim: Sendable {
        public let request: Request
        public let key: Stroke
    }
    public enum Transition: Sendable, Equatable {
        case open(UInt64)
        case close(UInt64)
    }
    public enum Output: Sendable {
        case key(Payload, hyper: Bool)
        case escape
    }
    public enum Effect: Sendable {
        case none
        case pass(hyper: Bool, observe: Payload?)
        case trigger(held: Bool, tapped: Bool, cancel: Bool, escape: Bool)
        case binding(Engine.Outcome, Transition?, Instant)
        case repeatAI(Payload)
        case observe(Payload)
        case consult(Ticket)
        /// A nil marker means this batch goes directly through the callback
        /// proxy (or the tap has stopped). Otherwise acknowledge the last key.
        case post([Output], marker: UInt32?)
    }

    public var engine: Engine
    public var triggers: Set<UInt16>
    public var keys: [UInt16: Key]
    public var hyper = HyperKeyMachine()
    public var secureHeld = false
    public var recording = false
    public var card = TapCard.hidden
    public var snippetReturn = false
    public var tapSendsEscape = true
    public private(set) var seenTriggers: Set<UInt16> = []
    public private(set) var launcherWindow: Int?
    public private(set) var generation: UInt64 = 0
    public private(set) var installation: UInt64 = 0
    public private(set) var replaying: UInt32?
    public var capturing: Bool { buffer.isCapturing }
    public var visible: Bool { launcherWindow != nil }

    private let toggle: Action
    private let opens: @Sendable (Action) -> Bool
    private var heldTrigger: UInt16?
    private var swallowed: Set<UInt16> = []
    private var launcherKeys: Set<UInt16> = []
    private var buffer = Buffer()
    private var intendedVisible = false
    private var opening: Action?
    private var serial: UInt32 = 0

    // One FIFO. Only the head can be claimed by main. Followers retain
    // their original flags and time until their turn to go through route.
    private struct Head: Sendable {
        let ticket: Ticket
        let work: Claim
        var claimed = false
    }
    private var head: Head?

    // Main can enter a nested modal loop while handling a claim. Let the
    // FIFO advance on interrupt, but retain the press until its handler
    // returns. More than one handler may be suspended this way.
    private struct InterruptedClaim: Sendable {
        let key: Stroke
        var ownsRelease: Bool
        var release: Output?
    }
    private var interruptedClaims: [Ticket: InterruptedClaim] = [:]
    private var lateReplays: [Output] = []
    private var followers: ArraySlice<Stroke> = []
    private var reserved = 0  // leading followers already bound for the editor
    private var interrupted = false

    public init(engine: Engine, triggers: Set<UInt16>, keys: [UInt16: Key],
                toggle: Action, opens: @escaping @Sendable (Action) -> Bool) {
        self.engine = engine
        self.triggers = triggers
        self.keys = keys
        self.toggle = toggle
        self.opens = opens
    }

    /// The window can still be on screen after a close was requested.
    /// A delayed notification from that close cannot cancel the next open.
    public mutating func windowChanged(_ number: Int?, generation owner: UInt64) {
        guard owner == generation else { return }
        launcherWindow = number
        intendedVisible = visible
        if !visible {
            opening = nil
            buffer.cancel()
        }
    }

    public mutating func secureSummon(code: UInt16, at time: Instant) -> Effect {
        swallowed.insert(code)
        hyper.noteKeyWhileHeld()
        engine.cancel()
        return fire(toggle, at: time)
    }

    private mutating func fire(_ action: Action, at time: Instant) -> Effect {
        guard opens(action) else { return .binding(.fire(action), nil, time) }
        if intendedVisible && (action == toggle || action == opening) {
            generation &+= 1
            intendedVisible = false
            opening = nil
            buffer.cancel()
            return .binding(.fire(action), .close(generation), time)
        }
        guard !intendedVisible else { return .binding(.fire(action), nil, time) }
        generation &+= 1
        intendedVisible = true
        launcherWindow = nil
        opening = action
        buffer.beginCapture(at: time)
        return .binding(.fire(action), .open(generation), time)
    }

    public mutating func plan(_ id: UInt64, ready: Bool, now: Instant, inCallback: Bool = false) -> Effect {
        guard generation == id, capturing, head == nil, replaying == nil else { return .none }
        switch buffer.plan(panelVisible: visible, panelKey: ready, now: now) {
        case .wait: return .none
        case .repostAndFinish(let entries):
            opening = nil
            intendedVisible = visible
            return post(entries.map { $0.payload.output }, inCallback: inCallback)
        case .deliverAndFinish(let entries):
            opening = nil
            guard let first = entries.first else { return .none }
            // The ring precedes any new keys. Even a Return which closes
            // the launcher leaves the rest in the same recoverable FIFO.
            let rest = entries.dropFirst().map(\.payload)
            followers.insert(contentsOf: rest, at: followers.startIndex)
            reserved += rest.count
            return ask(.launcher, first.payload, now: now)
        }
    }

    private mutating func ask(_ request: Request, _ key: Stroke, now: Instant) -> Effect {
        serial &+= 1
        // The first glass frame can take longer than a normal UI decision.
        let timeout: Duration = if case .launcher = request { .seconds(1) } else { .milliseconds(250) }
        let ticket = Ticket(installation: installation, serial: serial, deadline: now + timeout)
        head = Head(ticket: ticket, work: Claim(request: request, key: key))
        return .consult(ticket)
    }

    /// A late main-loop block cannot handle a key already returned by the
    /// timer, nor can a timer return a key which main has begun handling.
    public mutating func claim(_ ticket: Ticket, now: Instant) -> Claim? {
        guard ticket == head?.ticket, head?.claimed == false, now < ticket.deadline else { return nil }
        guard let work = head?.work else { return nil }
        head?.claimed = true
        // Claim the release as well. If a modal call inside the handler
        // outlives the deadline, its orphan up must not reach another app.
        let key = work.key
        if case .launcher = work.request {
            if key.input == .up { launcherKeys.remove(key.code) }
            else { launcherKeys.insert(key.code) }
        } else {
            swallowed.insert(key.code)
        }
        return work
    }

    public mutating func expire(_ ticket: Ticket, now: Instant) -> Effect {
        guard ticket == head?.ticket, now >= ticket.deadline else { return .none }
        return interrupt(inCallback: false)
    }

    public mutating func complete(_ ticket: Ticket, took: Bool, now: Instant) -> [Effect] {
        guard ticket.installation == installation else { return [] }
        if let prior = interruptedClaims.removeValue(forKey: ticket) {
            guard !took else { return [] }
            if prior.ownsRelease {
                launcherKeys.remove(prior.key.code)
                swallowed.remove(prior.key.code)
            }
            lateReplays.append(prior.key.output)
            if let release = prior.release { lateReplays.append(release) }
            // Never replace an in-flight marker or disturb a newer claim.
            guard replaying == nil, head == nil else { return [] }
            return [post([], inCallback: false)]
        }
        guard let current = head, current.ticket == ticket, current.claimed else { return [] }
        head = nil
        let key = current.work.key
        var effects: [Effect] = []
        switch current.work.request {
        case .ai where !took:
            collect(route(key, now: now, checkedAI: true), key: key, into: &effects)
        case .launcher:
            if !took {
                launcherKeys.remove(key.code)
                return [flush(prefix: [key.output], inCallback: false)]
            }
        case .snippet, .record, .ai:
            if !took {
                swallowed.remove(key.code)
                effects.append(post([key.output], inCallback: false))
            }
        }
        resume(now: now, into: &effects)
        return effects
    }

    private mutating func post(_ items: [Output], inCallback: Bool) -> Effect {
        let items = lateReplays.isEmpty ? items : lateReplays + items
        lateReplays = []
        guard !items.isEmpty else { return .none }
        if inCallback { return .post(items, marker: nil) }
        serial &+= 1
        replaying = serial
        return .post(items, marker: serial)
    }

    /// No later physical event can pass a down still travelling from a
    /// session post to the tap. Ignore old markers, including after stop.
    public mutating func acknowledge(_ marker: UInt32, now: Instant, timeout: Bool = false) -> [Effect] {
        guard replaying == marker else { return [] }
        replaying = nil
        if interrupted || timeout {
            interrupted = false
            let effect = interrupt(inCallback: false)
            if case .none = effect { return [] }
            return [effect]
        }
        var effects: [Effect] = []
        resume(now: now, into: &effects)
        return effects
    }

    /// A key which arrived behind a consult or replay has already been
    /// swallowed. A later pass must be posted, never silently forgotten.
    private mutating func collect(_ effect: Effect, key: Stroke, into effects: inout [Effect]) {
        switch effect {
        case .pass(let hyper, let payload):
            if let payload { effects.append(.observe(payload)) }
            effects.append(post([.key(key.payload, hyper: hyper)], inCallback: false))
        case .trigger(let held, let tapped, let cancel, true):
            effects.append(.trigger(held: held, tapped: tapped, cancel: cancel, escape: false))
            effects.append(post([.escape], inCallback: false))
        case .none: break
        default: effects.append(effect)
        }
    }

    private mutating func resume(now: Instant, into effects: inout [Effect]) {
        if head == nil, replaying == nil, !lateReplays.isEmpty {
            effects.append(post([], inCallback: false))
        }
        while head == nil, replaying == nil, let key = followers.popFirst() {
            if reserved > 0 {
                reserved -= 1
                if !intendedVisible {
                    followers.insert(key, at: followers.startIndex)
                    effects.append(flush(prefix: [], inCallback: false))
                    break
                }
                effects.append(ask(.launcher, key, now: now))
            } else {
                collect(route(key, now: now, checkedAI: false), key: key, into: &effects)
            }
        }
        if followers.isEmpty { followers = [] }
    }

    /// Outside click, loss of the tap, or an unanswered consultation.
    /// The claimed head belongs to main. It is never in the returned batch.
    public mutating func interrupt(inCallback: Bool) -> Effect {
        if replaying != nil {
            interrupted = true
            return .none
        }
        var prefix: [Output] = []
        if case .repostAndFinish(let entries) = buffer.interrupt() {
            opening = nil
            intendedVisible = visible
            prefix = entries.map { $0.payload.output }
        }
        if let head {
            let key = head.work.key
            if head.claimed {
                interruptedClaims[head.ticket] = InterruptedClaim(key: key, ownsRelease: key.input != .up)
            } else {
                followers.insert(key, at: followers.startIndex)
            }
        }
        head = nil
        return flush(prefix: prefix, inCallback: inCallback)
    }

    /// Remember a swallowed release for a possible late decline. A new
    /// down takes ownership even when the previous release was missed.
    private mutating func trackRelease(_ key: Stroke) {
        guard !interruptedClaims.isEmpty, key.input != .autoRepeat,
              let ticket = interruptedClaims.first(where: { $0.value.ownsRelease && $0.value.key.code == key.code })?.key
        else { return }
        interruptedClaims[ticket]?.ownsRelease = false
        if key.input == .up { interruptedClaims[ticket]?.release = key.output }
    }

    private mutating func flush(prefix: [Output], inCallback: Bool) -> Effect {
        var items = prefix
        for var key in followers {
            // Unrouted followers can contain both edges of a trigger.
            // Apply them in order, without firing bindings or tap-Escape.
            if key.replayHyper == nil {
                if triggers.contains(key.code) || key.code == heldTrigger {
                    _ = route(key, now: key.time, checkedAI: true)
                    continue
                }
                if key.input != .up { hyper.noteKeyWhileHeld() }
                key.replayHyper = hyper.isHeld
            }
            trackRelease(key)
            if key.input == .down {
                launcherKeys.remove(key.code)
                swallowed.remove(key.code)
            } else if launcherKeys.contains(key.code) || swallowed.contains(key.code) {
                if key.input == .up {
                    launcherKeys.remove(key.code)
                    swallowed.remove(key.code)
                }
                continue
            }
            items.append(key.output)
        }
        reserved = 0
        followers = []
        return post(items, inCallback: inCallback)
    }

    public mutating func stop() -> Effect {
        installation &+= 1
        replaying = nil
        interrupted = false
        let effect = interrupt(inCallback: true)
        interruptedClaims.removeAll()
        hyper.release()
        secureHeld = false
        heldTrigger = nil
        swallowed.removeAll()
        launcherKeys.removeAll()
        engine.cancel()
        buffer = .init()
        return effect
    }

    public mutating func receive(_ key: Stroke) -> Effect {
        guard key.input != .flagsChanged else { return .pass(hyper: false, observe: nil) }
        if head != nil || replaying != nil {
            followers.append(key)
            if followers.count >= 256 {
                // Fail open if even the replay acknowledgement never arrives.
                let proxy = replaying == nil
                replaying = nil
                interrupted = false
                return interrupt(inCallback: proxy)
            }
            return .none
        }
        return route(key, now: key.time, checkedAI: false, inCallback: true)
    }

    private func consultCard(_ key: Key?, _ modifiers: Modifiers) -> Bool {
        guard card != .hidden, !engine.isPending, !capturing else { return false }
        let undo = key == .character("z") && modifiers == .command
        if intendedVisible { return undo && card == .undo }
        let escape = key == .named(.escape) && modifiers.isEmpty
        switch card {
        case .hidden: return false
        case .note: return escape
        case .undo: return escape || undo
        case .interactive: return true
        }
    }

    private mutating func route(_ stroke: Stroke, now: Instant, checkedAI: Bool, inCallback: Bool = false) -> Effect {
        let code = stroke.code
        let input = stroke.input
        let trigger = triggers.contains(code)
        if trigger || code == heldTrigger {
            if secureHeld {
                hyper.release()
                secureHeld = false
            }
            if input == .up {
                if code == heldTrigger { heldTrigger = nil }
                let tapped = trigger && hyper.triggerUp(at: stroke.time)
                if !trigger { hyper.release() }
                let cancel = tapped && engine.isPending
                if cancel { engine.cancel() }
                return .trigger(held: false, tapped: tapped, cancel: cancel, escape: tapped && !cancel && tapSendsEscape)
            }
            guard trigger, input == .down else { return .none }
            seenTriggers.insert(code)
            heldTrigger = code
            hyper.triggerDown(at: stroke.time)
            return .trigger(held: true, tapped: false, cancel: false, escape: false)
        }
        var stroke = stroke
        if stroke.replayHyper == nil { stroke.replayHyper = hyper.isHeld }
        trackRelease(stroke)
        if input != .up { hyper.noteKeyWhileHeld() }
        if input == .down {
            swallowed.remove(code)
            launcherKeys.remove(code)
        } else if swallowed.contains(code) {
            if input == .up { swallowed.remove(code) }
            return input == .autoRepeat && !engine.isPending && card == .interactive ? .repeatAI(stroke.payload) : .none
        }
        if recording && input != .up { return ask(.record(hyper: hyper.isHeld), stroke, now: now) }
        if input == .autoRepeat && engine.isPending { return .none }
        let key = keys[code]
        if input == .down {
            var modifiers = stroke.modifiers
            if hyper.isHeld { modifiers.formUnion(.hyper) }
            if !checkedAI && consultCard(key, modifiers) { return ask(.ai(key, modifiers), stroke, now: now) }
            if let key {
                let outcome = engine.handle(Chord(key, modifiers), at: stroke.time)
                if outcome != .passThrough {
                    swallowed.insert(code)
                    if case .fire(let action) = outcome { return fire(action, at: stroke.time) }
                    return .binding(outcome, nil, stroke.time)
                }
            } else if engine.isPending {
                engine.cancel()
                swallowed.insert(code)
                return .binding(.cancelled, nil, stroke.time)
            }
        }
        if launcherKeys.contains(code) {
            if input == .up { launcherKeys.remove(code) }
            if intendedVisible && input == .autoRepeat { return ask(.launcher, stroke, now: now) }
            return .none
        }
        if buffer.onInput(input, code: code, at: stroke.time, payload: stroke) == .swallow {
            return plan(generation, ready: false, now: now, inCallback: inCallback)
        }
        if intendedVisible && !capturing && !recording && input == .down {
            return ask(.launcher, stroke, now: now)
        }
        let typed = input != .up && !hyper.isHeld
        if typed && snippetReturn && key == .named(.return) && stroke.modifiers.isEmpty {
            return ask(.snippet, stroke, now: now)
        }
        return .pass(hyper: hyper.isHeld, observe: typed ? stroke.payload : nil)
    }
}
