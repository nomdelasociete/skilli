import XCTest

/// Each character is one event. A trace always starts from fresh state, including
/// during shrinking. Keep failure labels specific and independent of step numbers.
/// Paste SKILLI_SIM_REPLAY=... before 'swift test --filter SimulationTests'.
struct Simulation {
    let name: String
    let alphabet: String
    let probes: [(name: String, trace: String)]
    let failure: (String) throws -> String?

    private func evaluate(_ trace: String) -> String? {
        do { return try failure(trace) }
        catch { return String(describing: error) }
    }

    /// SplitMix64. Draw directly from the ordered alphabet so neither hash
    /// order nor changes to Swift's random sampling affect a seed.
    struct Generator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func trace(_ alphabet: String, steps: Int) -> String {
            let codes = Array(alphabet.utf8)
            return String(decoding: (0..<steps).map { _ in
                codes[Int(next() % UInt64(codes.count))]
            }, as: UTF8.self)
        }
    }

    /// Try every starting offset, including overlapping blocks. Restart at
    /// full width after each success. For very long traces return the best
    /// nonempty witness so far after 5,000 replays.
    func shrink(_ trace: String, preserving label: String) -> String {
        var remaining = 5_000
        var bytes = Array(trace.utf8)
        restart: while bytes.count > 1 {
            for size in (1..<bytes.count).reversed() {
                for start in 0...(bytes.count - size) {
                    if remaining == 0 { break restart }
                    remaining -= 1
                    var candidate = bytes
                    candidate.removeSubrange(start..<(start + size))
                    let shorter = String(decoding: candidate, as: UTF8.self)
                    if evaluate(shorter) == label {
                        bytes = candidate
                        continue restart
                    }
                }
            }
            break
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func accepts(_ trace: String) -> Bool {
        !trace.isEmpty && trace.allSatisfy { $0.isASCII && alphabet.contains($0) }
    }

    func run(seed: UInt64, cases: Int, steps: Int, replay: String?) {
        func check(_ trace: String, _ source: String) -> Bool {
            guard accepts(trace) else {
                XCTFail("\(name) \(source) contains unknown opcodes")
                return false
            }
            guard let label = evaluate(trace) else { return true }
            let minimal = shrink(trace, preserving: label)
            XCTFail("\(name) \(source): \(label) SKILLI_SIM_REPLAY=\(minimal) seed=\(seed)")
            return false
        }
        if let replay {
            _ = check(replay, "replay")
            return
        }
        for probe in probes {
            if !check(probe.trace, probe.name) { return }
        }
        var generator = Generator(state: seed)
        for index in 0..<cases {
            if !check(generator.trace(alphabet, steps: steps), "case \(index)") { return }
        }
    }
}

final class SimulationTests: XCTestCase {
    func testStateMachines() throws {
        let env = ProcessInfo.processInfo.environment
        guard let seed = UInt64(env["SKILLI_SIM_SEED"] ?? "1"),
              let cases = Int(env["SKILLI_SIM_CASES"] ?? "64"), cases > 0,
              let steps = Int(env["SKILLI_SIM_STEPS"] ?? "48"), steps > 0 else {
            return XCTFail("Expected an unsigned simulation seed and positive case and step counts")
        }
        let replay = env["SKILLI_SIM_REPLAY"]
        if replay == "" { return XCTFail("SKILLI_SIM_REPLAY must contain at least one opcode") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let lanes: [Simulation] = [.keyboard, try .clipboard(in: folder), .launcher, .recorder]
        // A short witness may be legal in several lanes. Run every match
        // without consuming any random numbers or prefixing a lane id.
        let matching = lanes.filter { lane in replay.map(lane.accepts) ?? true }
        guard !matching.isEmpty else { return XCTFail("No lane accepts SKILLI_SIM_REPLAY") }
        for lane in matching {
            lane.run(seed: seed, cases: cases, steps: steps, replay: replay)
        }
    }

    func testShrinkingStopsAtTheReplayBudget() {
        let trace = String(repeating: "a", count: 101)
        var evaluations = 0
        let lane = Simulation(name: "budget", alphabet: "a", probes: []) { candidate in
            evaluations += 1
            return candidate == trace ? "all required" : nil
        }
        XCTAssertFalse(lane.accepts(""))
        XCTAssertEqual(lane.shrink(trace, preserving: "all required"), trace)
        XCTAssertEqual(evaluations, 5_000)
    }

    func testShrinkingPreservesTheFirstFailure() throws {
        let broken = Simulation(name: "switch", alphabet: "onx.", probes: []) { trace in
            var on = false
            for event in trace {
                switch event {
                case "o": on = true
                case "n" where on: return "still on"
                case "x": return "other fault"
                default: break
                }
            }
            return nil
        }
        var first = Simulation.Generator(state: 1)
        var second = first
        XCTAssertEqual(first.next(), 0x910A2DEC89025CC1)
        XCTAssertEqual(second.next(), 0x910A2DEC89025CC1)
        for _ in 0..<64 {
            let noise = first.trace("onx.", steps: 48)
            XCTAssertEqual(noise, second.trace("onx.", steps: 48))
            let trace = "..o....nx" + noise
            let label = try XCTUnwrap(broken.failure(trace))
            XCTAssertEqual(label, "still on")
            let minimal = broken.shrink(trace, preserving: label)
            XCTAssertEqual(minimal, "on")
            XCTAssertEqual(broken.shrink(trace, preserving: label), minimal)
        }
    }
}
