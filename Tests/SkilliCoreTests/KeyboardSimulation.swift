import SkilliCore

extension Simulation {
    static var keyboard: Simulation {
        Simulation(name: "keyboard", alphabet: "hHkuUrRKxstTcl", probes: [
            ("tap at threshold and after it", "httHhtttH"),
            ("chord while held and after release", "hkuHhkHu"),
            ("fresh press clears a missed up", "hkrHukr"),
            ("released keys stop swallowing repeats", "hkuHKrUR"),
            ("repeat to visible list", "hkukR"),
            ("Secure Input hides release", "hkssHurt"),
            ("timeout by timer and by next chord", "hkTuhktttu"),
            ("cancel and replace pending bindings", "hkcuHhklkH")
        ]) { trace in
            typealias Engine = BindingEngine<String>
            let leader = Chord(.character("k"), .hyper)
            let tail = Chord(.character("u"))
            func bindings(single: Bool) throws -> Engine {
                var engine = Engine(timeout: .milliseconds(600))
                try engine.bind(single ? [leader] : [leader, tail], label: "Run", to: single ? "single" : "chain")
                return engine
            }

            var single = false
            var engine = try bindings(single: single)
            var hyper = HyperKeyMachine()
            var keys = HeldKeys()
            let origin = ContinuousClock.now
            var tick = 0
            var secure = false
            // Deadlines in 200 ms ticks. nil means released / not pending.
            var pressed: Int?
            var used = false
            var expires: Int?
            var taken: Set<UInt16> = []

            for event in trace {
                let now = origin + .milliseconds(tick * 200)
                switch event {
                case "t": tick += 1
                case "T":
                    tick += 3
                    if engine.expireIfNeeded(at: now + .milliseconds(600)) != (expires != nil) { return "timer expiry" }
                    expires = nil
                case "c":
                    engine.cancel()
                    expires = nil
                case "l":
                    single.toggle()
                    engine = try bindings(single: single)
                    expires = nil
                case "s":
                    secure.toggle()
                    if !secure {
                        hyper.release()
                        pressed = nil
                    }
                case _ where secure: break // tap sees no keys
                case "h":
                    hyper.triggerDown(at: now)
                    if pressed == nil {
                        pressed = tick
                        used = false
                    }
                case "H":
                    let escape = hyper.triggerUp(at: now)
                    if escape && used { return "Escape after chord" }
                    if escape != (pressed.map { tick - $0 <= 2 && !used } ?? false) { return "tap threshold" }
                    pressed = nil
                case "K", "U":
                    let code: UInt16 = event == "K" ? 1 : 2
                    keys.released(code)
                    taken.remove(code)
                case "r", "R":
                    hyper.noteKeyWhileHeld()
                    if pressed != nil { used = true }
                    let code: UInt16 = event == "r" ? 1 : 2
                    let expected: HeldKeys.Press = !taken.contains(code) ? .new :
                        expires != nil && code == 2 ? .toList : .swallowed
                    if keys.press(code, isRepeat: true, listShown: engine.isPending, repeatsInList: code == 2) != expected {
                        return "repeat routing"
                    }
                default: // k, u, or an unbound x
                    hyper.noteKeyWhileHeld()
                    if pressed != nil { used = true }
                    let code: UInt16 = event == "k" ? 1 : event == "u" ? 2 : 3
                    if keys.press(code, isRepeat: false, listShown: engine.isPending, repeatsInList: false) != .new {
                        return "missed key-up"
                    }
                    taken.remove(code)
                    let chord = Chord(.character(event), hyper.isHeld ? .hyper : [])
                    let outcome = engine.handle(chord, at: now)
                    if let deadline = expires, tick < deadline {
                        if outcome != (event == "u" ? .fire("chain") : .cancelled) { return "sequence resolution" }
                        expires = nil
                    } else if event == "k", pressed != nil, !single {
                        guard case let .pending(prefix, _, hints) = outcome,
                              prefix == [leader], hints.map(\.chord) == [tail] else { return "leader hints" }
                        expires = tick + 3
                    } else {
                        let fires = single && pressed != nil && event == "k"
                        if outcome != (fires ? .fire("single") : .passThrough) { return "root binding" }
                        expires = nil
                    }
                    if outcome != .passThrough {
                        keys.took(code)
                        taken.insert(code)
                    }
                }
                if hyper.isHeld != (pressed != nil) { return "stuck Hyper" }
                if engine.isPending != (expires != nil) { return "stale prefix" }
            }
            // End even a truncated trace as if the tap lost all releases.
            hyper.release()
            engine.cancel()
            if hyper.triggerUp(at: origin + .milliseconds(tick * 200)) || engine.isPending { return "stuck after reset" }
            for code: UInt16 in 1...3 {
                keys.released(code)
                if keys.press(code, isRepeat: true, listShown: false, repeatsInList: false) != .new {
                    return "stuck after key-up"
                }
            }
            return nil
        }
    }
}
