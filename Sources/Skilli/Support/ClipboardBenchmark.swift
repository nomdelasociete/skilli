import CryptoKit
import Foundation
import SkilliCore

/// Same 1,000 synthetic copies and FTS queries in each mode. Includes a
/// full snapshot in save time. No access to the user's files or Keychain.
struct ClipboardBenchmark: Codable {
    struct Result: Codable {
        let openMs: Double
        let searchMedianMs: Double
        let saveMs: Double
        let footprintMB: Double
    }

    let plain: Result
    let encrypted: Result

    private struct Key: ClipboardKeyProvider {
        let value = SymmetricKey(size: .bits256)
        func key(createIfMissing: Bool) throws -> SymmetricKey { value }
    }

    static func measure() throws -> Self {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Clipboard", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = Key()
        let seed = try ClipboardStore(folder: folder)
        for id in 0..<1_000 {
            try seed.add(.init(kind: .text, text: "Meeting notes for project \(id) in April", hash: String(id)))
        }
        try seed.close()

        func measureMode() throws -> Result {
            let start = ContinuousClock.now
            let store = try ClipboardStore(folder: folder, provider: key)
            let opened = ContinuousClock.now - start
            var times: [Double] = []
            for _ in 0..<30 {
                for query in ["me", "project", "april", "567"] {
                    let before = ContinuousClock.now
                    _ = store.search(query)
                    times.append((ContinuousClock.now - before).milliseconds)
                }
            }
            let memory = Metrics.memoryFootprintMB() ?? 0
            let before = ContinuousClock.now
            try store.setPinned(true, for: 1)
            try store.flush()
            let saved = ContinuousClock.now - before
            try store.close()
            return Result(openMs: opened.milliseconds, searchMedianMs: times.sorted()[times.count / 2],
                          saveMs: saved.milliseconds, footprintMB: memory)
        }

        let plain = try measureMode()
        try ClipboardStore(folder: folder).convert(using: key)
        return try Self(plain: plain, encrypted: measureMode())
    }
}
