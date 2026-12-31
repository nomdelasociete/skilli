import AppKit
import Carbon.HIToolbox
import SkilliCore
import os

/// A copy of the callback argument, transferred through the routing lock.
/// The posting path makes its own copy before changing flags or a marker.
private struct TapKey: @unchecked Sendable {
    let event: CGEvent
    static let replayPrefix: Int64 = 0x534B_5250_0000_0000
}

/// Turns raw key events into Hyper state, chords, and binding outcomes.
///
/// Swallowed key-downs remember their key code so the matching key-up (and
/// any auto-repeat) is swallowed too; apps never see half a key press.
@MainActor
final class KeyRouter {
    typealias ActionHandler = @MainActor (SkilliAction, ContinuousClock.Instant) -> Void

    private typealias Routing = TapRouting<SkilliAction, TapKey>
    private nonisolated let routing: OSAllocatedUnfairLock<Routing>
    private var transition: UInt64?
    private var windowOwner: UInt64 = 0
    private let layout: KeyboardLayout
    private let overlay: LeaderOverlay
    private let onAction: ActionHandler
    private var expiryTimer: Timer?
    private lazy var tap = EventTap { [weak self] proxy, type, event in
        self?.handle(proxy, type, event) ?? .pass
    }
    private lazy var secureHotKeys = SecureInputHotKeys(
        layout: layout, triggers: routing.withLock { $0.triggers },
        hyperIsHeld: { [weak self] in self?.routing.withLock { $0.hyper.isHeld } ?? false },
        onHyper: { [weak self] held in
            guard let self else { return }
            self.routing.withLock {
                $0.secureHeld = held
                if held { $0.hyper.triggerDown(at: .now) } else { $0.hyper.release() }
            }
            if held { self.watchSecureInput() } else { self.stopWatchingSecureInput() }
            self.onHyperChange?(held, false)
        },
        onLauncher: { [weak self] code in
            guard let self else { return }
            // Arm before activating the app: as soon as Secure Input lifts
            // the tap can already receive the first letter.
            let now = ContinuousClock.now
            let effect = self.routing.withLock { $0.secureSummon(code: code, at: now) }
            self.armDeadline(effect)
            self.perform(effect)
        }
    )

    init(
        engine: BindingEngine<SkilliAction>,
        triggerKeyCodes: Set<CGKeyCode>,
        layout: KeyboardLayout,
        overlay: LeaderOverlay,
        onAction: @escaping ActionHandler
    ) {
        routing = OSAllocatedUnfairLock(initialState: Routing(
            engine: engine, triggers: triggerKeyCodes, keys: layout.keysByCode,
            toggle: .toggleLauncher, opens: { $0.mayOpenLauncher }))
        self.layout = layout
        self.overlay = overlay
        self.onAction = onAction
        layout.onRebuild = { [weak self] keys in self?.routing.withLock { $0.keys = keys } }
    }

    /// The Hyper trigger changed after a keyboard driver came up unmapped.
    func useTriggers(_ keyCodes: Set<CGKeyCode>) {
        routing.withLock { $0.triggers = keyCodes }
        secureHotKeys.useTriggers(keyCodes)
    }

    func start() -> Bool {
        guard tap.start() else { return false }
        secureHotKeys.replaceChords(routing.withLock { $0.engine.singleChords(for: .toggleLauncher) })
        secureHotKeys.start()
        return true
    }

    /// The key tap removed (Accessibility gone): nothing swallowed after.
    func stop() {
        secureHotKeys.stop()
        stopWatchingSecureInput()
        tap.stop()
        endSequence()
        let effect = routing.withLock { $0.stop() }
        if case .post(let items, _) = effect { post(items, marker: nil, proxy: nil) }
    }

    /// Accessibility gone while the tap ran (`EventTap.onAccessLost`).
    var onAccessLost: (() -> Void)? {
        get { tap.onAccessLost }
        set { tap.onAccessLost = newValue }
    }

    var isRunning: Bool {
        tap.isRunning
    }

    /// `EventTap.timeouts`.
    var tapTimeouts: Int { tap.timeouts }

    /// Made and not stopped (`EventTap.isInstalled`).
    var isInstalled: Bool {
        tap.isInstalled
    }

    /// Trigger keys our tap has actually seen. When another Hyper tool's tap
    /// runs first (Raycast), the trigger never reaches us and Hyper arrives
    /// as ⌘⌃⌥⇧ flags instead; tap-for-Escape is then that tool's job.
    func receivesTrigger(_ keyCode: CGKeyCode) -> Bool {
        routing.withLock { $0.seenTriggers.contains(keyCode) }
    }

    var launcherReady: () -> Bool = { false }

    var launcherVisible: () -> Bool = { false }

    func launcherWindowChanged(_ number: Int?) {
        if number != nil {
            windowOwner = transition ?? routing.withLock { $0.generation }
        }
        let owner = transition ?? windowOwner
        routing.withLock { $0.windowChanged(number, generation: owner) }
    }

    func cardChanged(_ card: TapCard) {
        routing.withLock { $0.card = card }
    }

    func watchSnippetReturn(_ enabled: Bool) {
        routing.withLock { $0.snippetReturn = enabled }
    }

    /// Tap the Hyper trigger alone to send Escape (Settings → Keys).
    var tapSendsEscape: Bool {
        get { routing.withLock { $0.tapSendsEscape } }
        set { routing.withLock { $0.tapSendsEscape = newValue } }
    }

    /// Our Hyper trigger pressed (true) or released (false; `tapped` when
    /// alone, which sends Escape): the welcome's live Hyper Key step.
    var onHyperChange: ((_ held: Bool, _ tapped: Bool) -> Void)?

    /// While Settings records a shortcut, every key goes to the recorder
    /// (Hyper applied) instead of the bindings, so existing shortcuts — ours
    /// or other apps' global hotkeys — can be typed and re-recorded.
    var isRecording = false {
        didSet {
            secureHotKeys.isRecording = isRecording
            routing.withLock { [isRecording] in
                $0.recording = isRecording
                if isRecording { $0.engine.cancel() }
            }
            if isRecording { endSequence() }
        }
    }
    var recordHandler: ((CGEvent) -> Bool)?

    /// Swaps in bindings edited in Settings.
    func replaceEngine(_ engine: BindingEngine<SkilliAction>) {
        routing.withLock { $0.engine = engine }
        endSequence()
        secureHotKeys.replaceChords(engine.singleChords(for: .toggleLauncher))
    }

    /// Hands a key event to the launcher; returns `false` when it is hidden.
    ///
    /// While the launcher is visible every unbound key goes to it through
    /// here. The launcher opens from a hotkey our tap consumed, so macOS
    /// never sees skil.li receive input and may keep keyboard focus on the
    /// previous app; typing must not depend on that.
    var forwardToLauncher: ((CGEvent) -> Bool)?

    /// Keys for the AI card while it is up (Return, Esc, ⌘C, answers to its
    /// questions); `true` when used. Runs before the bindings, which then
    /// see every other key.
    var interceptForAI: ((Key?, Modifiers, CGKeyCode, CGEvent) -> Bool)?

    /// A held key the AI card took repeating (← or ⌫ held in its answer
    /// line): `true` when it used it. The repeat is swallowed either way.
    var repeatForAI: ((CGEvent) -> Bool)?

    /// Keys going on to the app in front, typed without Hyper: snippets
    /// watch them for their keywords. True holds the key back (↩ that
    /// ends a keyword: a chat would send it first).
    var onTypedKey: ((CGEvent) -> Bool)?

    /// While Secure Input is on (a password field, a terminal's Secure
    /// Keyboard Entry) the tap sees no key at all, so the trigger's release
    /// can be missed and Hyper would stay held. Watched while Hyper is
    /// held: once Secure Input has been on, Hyper is released when it ends
    /// (pressing the trigger again holds it again). The self-test swaps it.
    var secureInputEnabled: () -> Bool = { IsSecureEventInputEnabled() }
    private var secureWatch: Timer?
    private var secureInputSeen = false

    /// Runs on the source thread. No AppKit, main-queue waits or borrowed
    /// Core Graphics references escape the callback.
    private nonisolated func handle(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent) -> EventTap.Verdict {
        guard type == .keyDown || type == .keyUp else {
            let click = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
            let window = click ? Int(event.getIntegerValueField(.mouseEventWindowUnderMousePointer)) : nil
            let effect: Routing.Effect = routing.withLock { state in
                if let window, state.launcherWindow == window { return .none }
                return state.interrupt(inCallback: click)
            }
            emit(effect, proxy: click ? proxy : nil)
            return .pass
        }
        let marker = event.getIntegerValueField(.eventSourceUserData)
        if marker >> 32 == TapKey.replayPrefix >> 32 {
            let effects = routing.withLock { $0.acknowledge(UInt32(truncatingIfNeeded: marker), now: .now) }
            // The acknowledgement itself still has to pass. Inserting a
            // follower through this proxy would put it before that event.
            for effect in effects { emit(effect) }
            return .pass
        }
        guard let copy = event.copy() else { return .pass }
        let key = Routing.Stroke(TapKey(event: copy), at: .now,
            code: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
            input: type == .keyUp ? .up : event.getIntegerValueField(.keyboardEventAutorepeat) != 0 ? .autoRepeat : .down,
            modifiers: Modifiers(event.flags))
        let effect = routing.withLock { $0.receive(key) }
        if case .pass(let hyper, let observe) = effect {
            if hyper { event.flags.formUnion(.hyper) }
            if let observe { emit(.observe(observe)) }
            return .pass
        }
        emit(effect, proxy: proxy)
        return .swallow
    }

    private nonisolated func emit(_ effect: Routing.Effect, proxy: CGEventTapProxy? = nil) {
        switch effect {
        case .none, .pass: return
        case .post(let items, let marker):
            post(items, marker: marker, proxy: marker == nil ? proxy : nil)
            return
        case .trigger(_, _, _, true):
            // A Hyper tap precedes the very next physical key, even if
            // main is busy. tapPostEvent skips upstream taps.
            post([.escape], marker: nil, proxy: proxy)
        default: break
        }
        armDeadline(effect)
        let installation = routing.withLock { $0.installation }
        onKeyboardRunLoop { [weak self] in
            guard let self, self.routing.withLock({ $0.installation == installation }) else { return }
            self.perform(effect)
        }
    }

    private nonisolated func post(_ items: [Routing.Output], marker: UInt32?, proxy: CGEventTapProxy?) {
        func send(_ event: CGEvent, last: Bool) {
            let tag = last ? marker.map { TapKey.replayPrefix | Int64($0) } : nil
            event.setIntegerValueField(.eventSourceUserData, value: tag ?? SyntheticKeys.marker)
            if let proxy { event.tapPostEvent(proxy) }
            else { event.post(tap: .cgSessionEventTap) }
        }
        for (index, item) in items.enumerated() {
            let last = index == items.count - 1
            switch item {
            case .key(let key, let hyper):
                guard let event = key.event.copy() else { continue }
                if hyper { event.flags.formUnion(.hyper) }
                send(event, last: last)
            case .escape:
                let source = CGEventSource(stateID: .privateState)
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: down) else { continue }
                    event.flags = []
                    send(event, last: last && !down)
                }
            }
        }
        if let marker {
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self else { return }
                let effects = self.routing.withLock { $0.acknowledge(marker, now: .now, timeout: true) }
                for effect in effects { self.emit(effect) }
            }
        }
    }

    private nonisolated func armDeadline(_ effect: Routing.Effect) {
        let queue = DispatchQueue.global(qos: .userInteractive)
        switch effect {
        case .consult(let ticket):
            let delay = max(0, (ticket.deadline - .now).milliseconds / 1_000)
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.emit(self.routing.withLock { $0.expire(ticket, now: .now) })
            }
        case .binding(_, .open(let id), _):
            for seconds in [1, 2] {
                queue.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                    guard let self else { return }
                    self.emit(self.routing.withLock { $0.plan(id, ready: false, now: .now) })
                }
            }
        default: break
        }
    }

    private func perform(_ effect: Routing.Effect) {
        switch effect {
        case .none, .pass, .post: break
        case .repeatAI(let key): _ = repeatForAI?(key.event)
        case .observe(let key): _ = onTypedKey?(key.event)
        case .binding(let outcome, let change, let time):
            performBinding(outcome, change: change, at: time)
        case .trigger(let held, let tapped, let cancel, _):
            if !IsSecureEventInputEnabled() { _ = secureHotKeys.triggerReturnedToTap() }
            if held { watchSecureInput() } else { stopWatchingSecureInput() }
            onHyperChange?(held, tapped)
            if cancel { endSequence() }
        case .consult(let ticket):
            guard let work = routing.withLock({ $0.claim(ticket, now: .now) }) else { return }
            let event = work.key.payload.event
            let took: Bool
            switch work.request {
            case .ai(let key, let modifiers):
                took = interceptForAI?(key, modifiers, work.key.code, event) == true
            case .snippet: took = onTypedKey?(event) == true
            case .launcher: took = forwardToLauncher?(event) == true
            case .record(let hyper):
                if hyper { event.flags.formUnion(.hyper) }
                took = recordHandler?(event) == true
            }
            let effects = routing.withLock { $0.complete(ticket, took: took, now: .now) }
            for next in effects { emit(next) }
        }
    }

    private func performBinding(_ outcome: Routing.Engine.Outcome, change: Routing.Transition?, at time: ContinuousClock.Instant) {
        switch outcome {
        case .passThrough: break
        case .pending(let prefix, let title, let hints):
            overlay.show(prefix: prefix, title: title, hints: hints.map(LeaderOverlay.Row.init))
            scheduleExpiry()
        case .cancelled: endSequence()
        case .fire(let action):
            endSequence()
            let previous = transition
            defer { transition = previous }
            switch change {
            case .close(let id):
                transition = id
                if launcherVisible() { onAction(.toggleLauncher, time) }
            case .open(let id):
                guard routing.withLock({ $0.generation == id && $0.capturing }) else { return }
                transition = id
                onAction(action, time)
                if case .quicklink = action, !launcherVisible() {
                    emit(routing.withLock { $0.generation == id ? $0.interrupt(inCallback: false) : .none })
                } else {
                    finishSummon(id)
                }
            case nil: onAction(action, time)
            }
        }
    }

    private func finishSummon(_ id: UInt64) {
        let ready = launcherReady()
        let (effect, waiting) = routing.withLock { state in
            (state.plan(id, ready: ready, now: .now), state.generation == id && state.capturing)
        }
        emit(effect)
        if waiting {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                onKeyboardRunLoop { [weak self] in self?.finishSummon(id) }
            }
        }
    }

    private func watchSecureInput() {
        stopWatchingSecureInput()
        secureWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSecureInput() }
        }
    }

    private func stopWatchingSecureInput() {
        secureWatch?.invalidate()
        secureWatch = nil
        secureInputSeen = false
    }

    private func checkSecureInput() {
        guard routing.withLock({ $0.hyper.isHeld }) else { return stopWatchingSecureInput() }
        if secureInputEnabled() {
            secureInputSeen = true
        } else if secureInputSeen {
            routing.withLock { $0.hyper.release() }
            stopWatchingSecureInput()
            onHyperChange?(false, false)
            Log.input.notice("Hyper released: Secure Input may have hidden the trigger's release")
        }
    }

    private func scheduleExpiry() {
        expiryTimer?.invalidate()
        expiryTimer = Timer.scheduledTimer(withTimeInterval: routing.withLock { $0.engine.timeout.milliseconds } / 1_000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.routing.withLock({ $0.engine.expireIfNeeded(at: .now) }) {
                    self.overlay.hide()
                }
            }
        }
    }

    private func endSequence() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        overlay.hide()
    }
}
