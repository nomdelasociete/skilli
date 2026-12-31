import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SkilliCore

/// The tap never hands out its borrowed callback argument. The copy has a
/// single consumer (main, or the repost path), transferred by the lock or
/// dispatch queue. ARC releases it on delivery, cancellation and shutdown.
struct TapKey: @unchecked Sendable {
    let event: CGEvent
    let time = ContinuousClock.now
    let code: CGKeyCode
    let input: SummonKeyBuffer<TapKey>.Input

    init?(_ type: CGEventType, _ event: CGEvent) {
        guard let copy = event.copy() else { return nil }
        self.event = copy
        code = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        input = type == .keyUp ? .up : event.getIntegerValueField(.keyboardEventAutorepeat) != 0 ? .autoRepeat : .down
    }

    func repost() {
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticKeys.marker)
        event.post(tap: .cgSessionEventTap)
    }
}

/// Value state under KeyRouter's lock. Never call out to the UI here.
struct TapRouting: Sendable {
    typealias Buffer = SummonKeyBuffer<TapKey>
    typealias Engine = BindingEngine<SkilliAction>

    enum Effect: Sendable {
        case none
        case trigger(held: Bool, tapped: Bool, cancel: Bool)
        case binding(Engine.Outcome, summon: UInt64?)
        case close
        case record, launcher, repeatAI, typed
        case consult
        case spill(Buffer.Plan)
    }

    struct Decision: Sendable {
        let swallow: Bool
        let hyper: Bool
        let effect: Effect
        static func take(_ effect: Effect = .none) -> Self {
            Self(swallow: true, hyper: false, effect: effect)
        }
    }

    var engine: Engine
    var triggers: Set<CGKeyCode>
    var keys: [CGKeyCode: Key]
    var hyper = HyperKeyMachine()
    var heldTrigger: CGKeyCode?
    var secureHeld = false
    var seenTriggers: Set<CGKeyCode> = []
    var swallowed: Set<CGKeyCode> = []
    var launcherKeys: Set<CGKeyCode> = []
    var recording = false
    var card = false
    var snippetReturn = false
    var launcherWindow: Int?
    var visible: Bool { launcherWindow != nil }
    var buffer = Buffer()
    var summon: SkilliAction?
    var generation: UInt64 = 0
    var deferred = 0
    var installation: UInt64 = 0

    mutating func interrupt() -> Buffer.Plan {
        summon = nil
        return buffer.interrupt()
    }

    mutating func cancel() {
        summon = nil
        buffer.cancel()
    }

    mutating func plan(ready: Bool) -> Buffer.Plan {
        let plan = buffer.plan(panelVisible: visible, panelKey: ready, now: .now)
        if !buffer.isCapturing { summon = nil }
        if case .deliverAndFinish(let entries) = plan {
            for entry in entries {
                if entry.input == .up { launcherKeys.remove(entry.code) }
                else { launcherKeys.insert(entry.code) }
            }
        }
        return plan
    }

    mutating func fire(_ action: SkilliAction, at time: ContinuousClock.Instant) -> Decision {
        if action.mayOpenLauncher {
            if action == summon {
                cancel()
                return .take(.close)
            }
            if !visible && !buffer.isCapturing {
                generation &+= 1
                summon = action
                buffer.beginCapture(at: time)
                return .take(.binding(.fire(action), summon: generation))
            }
        }
        return .take(.binding(.fire(action), summon: nil))
    }

    func aiInput(_ stroke: TapKey) -> (Key?, Modifiers)? {
        guard stroke.input == .down, card, !engine.isPending, !recording,
              !triggers.contains(stroke.code), heldTrigger != stroke.code,
              !buffer.isCapturing else { return nil }
        let key = keys[stroke.code]
        var modifiers = Modifiers(stroke.event.flags)
        if hyper.isHeld { modifiers.formUnion(.hyper) }
        // Only undo can reach a card under the launcher.
        if visible && !(key == .character("z") && modifiers == .command) { return nil }
        return (key, modifiers)
    }

    /// The card and a possible snippet-ending Return need live AppKit
    /// state. Reserve those keys and any followers until the decision,
    /// preserving order even if the up arrives before main gets the down.
    mutating func route(_ stroke: TapKey, consulted: Bool = false, aiTook: Bool = false) -> Decision {
        let code = stroke.code
        let input = stroke.input
        let delimiter = snippetReturn && !visible && !buffer.isCapturing && !hyper.isHeld
            && input != .up && (Int(code) == kVK_Return || Int(code) == kVK_ANSI_KeypadEnter)
            && Modifiers(stroke.event.flags).isEmpty
        if !consulted && (deferred > 0 || aiInput(stroke) != nil || delimiter) {
            deferred += 1
            return .take(.consult)
        }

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
                return .take(.trigger(held: false, tapped: tapped, cancel: cancel))
            }
            guard trigger, input == .down else { return .take() }
            seenTriggers.insert(code)
            heldTrigger = code
            hyper.triggerDown(at: stroke.time)
            return .take(.trigger(held: true, tapped: false, cancel: false))
        }
        if input != .up { hyper.noteKeyWhileHeld() }
        if input == .down {
            swallowed.remove(code)
            launcherKeys.remove(code)
        } else if swallowed.contains(code) {
            if input == .up { swallowed.remove(code) }
            return .take(input == .autoRepeat && !engine.isPending && card ? .repeatAI : .none)
        }
        if aiTook || recording && input != .up {
            swallowed.insert(code)
            if recording && hyper.isHeld { stroke.event.flags.formUnion(.hyper) }
            return .take(aiTook ? .none : .record)
        }
        if input == .autoRepeat && engine.isPending { return .take() }
        if input == .down {
            var modifiers = Modifiers(stroke.event.flags)
            if hyper.isHeld { modifiers.formUnion(.hyper) }
            if let key = keys[code] {
                let outcome = engine.handle(Chord(key, modifiers), at: stroke.time)
                if outcome != .passThrough {
                    swallowed.insert(code)
                    if case .fire(let action) = outcome { return fire(action, at: stroke.time) }
                    return .take(.binding(outcome, summon: nil))
                }
            } else if engine.isPending {
                engine.cancel()
                swallowed.insert(code)
                return .take(.binding(.cancelled, summon: nil))
            }
        }
        if launcherKeys.contains(code) {
            if input == .up { launcherKeys.remove(code) }
            return .take(visible && input != .up ? .launcher : .none)
        }
        if buffer.onInput(input, code: code, at: stroke.time, payload: stroke) == .swallow {
            let plan = plan(ready: false)
            if case .repostAndFinish = plan { return .take(.spill(plan)) }
            return .take()
        }
        if visible && !buffer.isCapturing && !recording && input == .down {
            launcherKeys.insert(code)
            return .take(.launcher)
        }
        let typed = input != .up && !hyper.isHeld
        return Decision(swallow: false, hyper: hyper.isHeld, effect: typed ? .typed : .none)
    }
}
