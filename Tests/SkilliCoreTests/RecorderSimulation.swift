import SkilliCore

extension Simulation {
    static var recorder: Simulation {
        Simulation(name: "recorder", alphabet: "bbbgprwls", probes: [
            ("late duplicate cannot rewind the sample clock", "bblb"),
            ("paused through restart", "bgppbwrbb"),
            ("stop during pause and begin again", "bpgsbb"),
            ("missing last buffers", "bggprg")
        ]) { trace in
            // Four frames per buffer, on an exact binary clock. Count active
            // frames independently of the timeline's host/sample clock mapping.
            var track = TrackTimeline(rate: 8, start: 0)
            var cursor = 0
            var active = 0
            var paused = false
            var deviceStart = 0
            var now: Double { Double(cursor) / 8 }

            func finish() -> String? {
                track.finish(at: now)
                track.finish(at: now + 1)
                if !track.place(sampleTime: Double(cursor - deviceStart), hostTime: now, frames: 4).isEmpty {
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
                    paused = false
                case "w": // device restarted on wake
                    deviceStart = cursor
                    track.restarted()
                case "s":
                    if let failure = finish() { return failure }
                    track = TrackTimeline(rate: 8, start: 0)
                    cursor = 0
                    active = 0
                    paused = false
                    deviceStart = 0
                case "l": // delayed duplicate wholly behind the write position
                    if cursor - deviceStart >= 8, track.written == active {
                        let old = cursor - 8
                        let late = track.place(sampleTime: Double(old - deviceStart), hostTime: Double(old) / 8, frames: 4)
                        if !late.isEmpty { return "duplicate audio" }
                    }
                default: // b delivers a buffer, g loses it
                    if event == "b" {
                        let missing = active - track.written
                        var expected: [TrackTimeline.Piece] = []
                        if !paused {
                            if missing > 0 { expected.append(.silence(missing)) }
                            expected.append(.frames(0..<4))
                        }
                        let pieces = track.place(sampleTime: Double(cursor - deviceStart), hostTime: now, frames: 4)
                        if pieces != expected { return "buffer placement" }
                    }
                    cursor += 4
                    if !paused { active += 4 }
                    if event == "b", !paused, track.written != active { return "frame count" }
                }
                if track.isPaused != paused { return "pause state" }
                if track.fileTime(of: now) != Double(active) / 8 { return "paused time counted" }
            }
            return finish()
        }
    }
}
