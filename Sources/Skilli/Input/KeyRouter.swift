import AppKit
import Carbon.HIToolbox
import SkilliCore
import os

/// Turns raw key events into Hyper state, chords, and binding outcomes.
///
/// Swallowed key-downs remember their key code so the matching key-up (and
/// any auto-repeat) is swallowed too; apps never see half a key press.
@MainActor
final class KeyRouter {
    typealias ActionHandler = @MainActor (SkilliAction, ContinuousClock.Instant) -> Void

    private nonisolated let routing: OSAllocatedUnfairLock<TapRouting>
    private let layout: KeyboardLayout
    private let overlay: LeaderOverlay
    private let onAction: ActionHandler
    private var expiryTimer: Timer?
    private lazy var tap = EventTap { [weak self] type, event in
        self?.handle(type, event) ?? .pass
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
            let decision = self.routing.withLock { state in
                state.swallowed.insert(code)
                state.hyper.noteKeyWhileHeld()
                state.engine.cancel()
                return state.fire(.toggleLauncher, at: now)
            }
            self.armDeadline(decision.effect)
            self.performBinding(decision.effect, at: now)
        }
    )

    init(
        engine: BindingEngine<SkilliAction>,
        triggerKeyCodes: Set<CGKeyCode>,
        layout: KeyboardLayout,
        overlay: LeaderOverlay,
        onAction: @escaping ActionHandler
    ) {
        routing = OSAllocatedUnfairLock(initialState: TapRouting(engine: engine, triggers: triggerKeyCodes, keys: layout.keysByCode))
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
        let plan = routing.withLock { state in
            let plan = state.interrupt()
            state.installation &+= 1
            state.deferred = 0
            state.hyper.release()
            state.heldTrigger = nil
            state.engine.cancel()
            state.swallowed.removeAll()
            state.launcherKeys.removeAll()
            state.buffer = .init()
            return plan
        }
        Self.repost(plan)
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

    func launcherWindowChanged(_ number: Int?) {
        routing.withLock {
            $0.launcherWindow = number
            if number == nil { $0.cancel() }
        }
    }

    func cardVisibilityChanged(_ visible: Bool) {
        routing.withLock { $0.card = visible }
    }

    func watchSnippetReturn(_ enabled: Bool) {
        routing.withLock { $0.snippetReturn = enabled }
    }

    /// Tap the Hyper trigger alone to send Escape (Settings → Keys).
    var tapSendsEscape = true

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

    /// Runs on the source thread. Only value-state decisions under lock,
    /// followed by one-way, FIFO dispatch. In particular no AppKit access,
    /// even when the previous key has main busy showing the launcher.
    private nonisolated func handle(_ type: CGEventType, _ event: CGEvent) -> EventTap.Verdict {
        guard type == .keyDown || type == .keyUp else {
            let click = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
            let window = click ? Int(event.getIntegerValueField(.mouseEventWindowUnderMousePointer)) : nil
            Self.repost(routing.withLock { state in
                if let window, state.launcherWindow == window { return .wait }
                return state.interrupt()
            })
            return .pass
        }
        guard let key = TapKey(type, event) else { return .pass }
        let (decision, installation) = routing.withLock { ($0.route(key), $0.installation) }
        if decision.hyper { event.flags.formUnion(.hyper) }
        switch decision.effect {
        case .none: break
        case .spill(let plan): Self.repost(plan)
        default:
            armDeadline(decision.effect)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.routing.withLock({ $0.installation == installation }) else {
                    if case .consult = decision.effect { key.repost() }
                    return
                }
                self.perform(decision.effect, key: key)
            }
        }
        return decision.swallow ? .swallow : .pass
    }

    private nonisolated static func repost(_ plan: TapRouting.Buffer.Plan) {
        if case .repostAndFinish(let entries) = plan {
            for entry in entries { entry.payload.repost() }
        }
    }

    /// Independent of the main run loop, even if no more keys come.
    private nonisolated func armDeadline(_ effect: TapRouting.Effect) {
        guard case .binding(_, let id?) = effect else { return }
        for seconds in [1, 2] {
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                guard let self else { return }
                Self.repost(self.routing.withLock { $0.generation == id ? $0.plan(ready: false) : .wait })
            }
        }
    }

    private func perform(_ effect: TapRouting.Effect, key: TapKey) {
        switch effect {
        case .none: break
        case .spill(let plan): Self.repost(plan)
        case .record: _ = recordHandler?(key.event)
        case .launcher: _ = forwardToLauncher?(key.event)
        case .repeatAI: _ = repeatForAI?(key.event)
        case .typed: _ = onTypedKey?(key.event)
        case .binding, .close: performBinding(effect, at: key.time)
        case .trigger(let held, let tapped, let cancel):
            if !IsSecureEventInputEnabled() { _ = secureHotKeys.triggerReturnedToTap() }
            if held { watchSecureInput() } else { stopWatchingSecureInput() }
            onHyperChange?(held, tapped)
            if cancel { endSequence() }
            else if tapped && tapSendsEscape { SyntheticKeys.press(CGKeyCode(kVK_Escape)) }
        case .consult:
            // No lock across a callback: a recording may replace bindings,
            // a key may close the card, and opening can pump the run loop.
            let input = routing.withLock { $0.aiInput(key) }
            let took = input.map { interceptForAI?($0.0, $0.1, key.code, key.event) == true } ?? false
            let decision = routing.withLock { $0.route(key, consulted: true, aiTook: took) }
            if decision.swallow {
                // A summon has now armed its own ring. New arrivals can
                // use it while main is busy ordering in the panel.
                routing.withLock { $0.deferred -= 1 }
                armDeadline(decision.effect)
                perform(decision.effect, key: key)
            } else {
                if case .typed = decision.effect, onTypedKey?(key.event) == true {
                    _ = routing.withLock { $0.swallowed.insert(key.code) }
                } else {
                    if decision.hyper { key.event.flags.formUnion(.hyper) }
                    key.repost()
                }
                routing.withLock { $0.deferred -= 1 }
            }
        }
    }

    private func performBinding(_ effect: TapRouting.Effect, at time: ContinuousClock.Instant) {
        guard case .binding(let outcome, let id) = effect else {
            endSequence()
            if routing.withLock({ $0.visible }) { onAction(.toggleLauncher, time) }
            return
        }
        switch outcome {
        case .passThrough: break
        case .pending(let prefix, let title, let hints):
            overlay.show(prefix: prefix, title: title, hints: hints.map(LeaderOverlay.Row.init))
            scheduleExpiry()
        case .cancelled: endSequence()
        case .fire(let action):
            endSequence()
            if let id, !routing.withLock({ $0.generation == id && $0.buffer.isCapturing }) { return }
            onAction(action, time)
            if let id {
                // A quicklink without a query opens the browser directly.
                if case .quicklink = action {
                    Self.repost(routing.withLock { $0.generation == id && !$0.visible ? $0.interrupt() : .wait })
                }
                finishSummon(id)
            }
        }
    }

    private func finishSummon(_ id: UInt64) {
        let ready = launcherReady()
        let plan: TapRouting.Buffer.Plan? = routing.withLock {
            guard $0.generation == id, $0.buffer.isCapturing else { return nil }
            return $0.plan(ready: ready)
        }
        guard let plan else { return }
        switch plan {
        case .wait:
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in self?.finishSummon(id) }
        case .deliverAndFinish(let entries):
            // Still in the same main queue item as show. Later live keys
            // can only run after this batch, including a held key's repeats.
            for entry in entries {
                if forwardToLauncher?(entry.payload.event) != true { break }
            }
        case .repostAndFinish: Self.repost(plan)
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
