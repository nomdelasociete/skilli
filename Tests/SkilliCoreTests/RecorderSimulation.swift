import SkilliCore

extension Simulation {
    static var recorder: Simulation {
        Simulation(name: "recorder", alphabet: "bbbbghdprwlLs", probes: [
            ("late host stamp followed by contiguous audio", "bh"),
            ("late duplicate cannot rewind the sample clock", "bblb"),
            ("backward sample step with live audio", "bdb"),
            ("very late duplicate after six seconds", "bbbbbbbbbbbbLb"),
            ("duplicate across a pause", "bprblb"),
            ("old buffer after restart", "bbwlb"),
            ("paused through restart", "bgppbwrbb"),
            ("stop during pause and begin again", "bpgsbb"),
            ("missing last buffers", "bggprg")
        ]) { trace in
            // Four frames per regular buffer on an exact binary clock. Count active
            // frames independently of the timeline's host/sample clock mapping.
            var track = TrackTimeline(rate: 8, start: 0)
            var cursor = 0
            var active = 0
            var paused = false
            var sample = 80
            var delivered: [(sample: Int, host: Double)] = []
            var hasRun = false
            var resumed = false
            var jumps: [Int] = []
            var now: Double { Double(cursor) / 8 }

            func finish() -> String? {
                track.finish(at: now)
                track.finish(at: now + 1)
                if !track.place(sampleTime: Double(sample), hostTime: now, frames: 4).isEmpty {
                    return "frames past stop"
                }
                let missing = active - track.written
                if track.tail() != (missing > 0 ? .silence(missing) : nil) { return "tail length" }
                if track.overshoot() != 0 || track.written != active || track.tail() != nil { return "final length" }
                return nil
            }

            for event in trace {
                switch event {
                case "p":
                    track.pause(at: now)
                    paused = true
                case "r":
                    track.resume(at: now)
                    if paused && hasRun { resumed = true }
                    paused = false
                case "w": // device restarted on wake
                    sample = 80
                    hasRun = false
                    resumed = false
                    track.restarted()
                case "s":
                    if let failure = finish() { return failure }
                    track = TrackTimeline(rate: 8, start: 0)
                    cursor = 0
                    active = 0
                    paused = false
                    sample = 80
                    delivered = []
                    hasRun = false
                    resumed = false
                    jumps = []
                case "l", "L": // replay an actual delivery, even across device changes
                    let old = event == "l" ? delivered.dropLast().last : delivered.first
                    if let old, event == "l" || now - old.host > 5 {
                        let late = track.place(sampleTime: Double(old.sample), hostTime: old.host, frames: 4)
                        if !late.isEmpty { return "duplicate audio" }
                    }
                case "h":
                    // A delayed callback drains a single frame stamped half a
                    // second late, then the next four normally stamped frames.
                    guard hasRun, !paused, !resumed, track.written == active else { continue }
                    let late = track.place(sampleTime: Double(sample), hostTime: now + 0.5, frames: 1)
                    if late != [.frames(0..<1)] { return "late host stamp" }
                    cursor += 1
                    sample += 1
                    active += 1
                    fallthrough
                default: // b delivers a buffer, g loses it, d steps back four seconds
                    if event != "g" {
                        let missing = active - track.written
                        var expected: [TrackTimeline.Piece] = []
                        if !paused {
                            if event == "d" && missing == 0 { sample -= 32 }
                            if resumed { jumps.append(missing) }
                            hasRun = true
                            resumed = false
                            delivered.append((sample, now))
                            if missing > 0 { expected.append(.silence(missing)) }
                            expected.append(.frames(0..<4))
                        }
                        let pieces = track.place(sampleTime: Double(sample), hostTime: now, frames: 4)
                        if pieces != expected { return "buffer placement" }
                    }
                    sample += 4
                    cursor += 4
                    if !paused { active += 4 }
                    if event != "g", !paused, track.written != active { return "frame count" }
                }
                if track.resumeJumps != jumps { return "resume jumps" }
                if track.isPaused != paused { return "pause state" }
                if track.fileTime(of: now) != Double(active) / 8 { return "paused time counted" }
            }
            return finish()
        }
    }
}
