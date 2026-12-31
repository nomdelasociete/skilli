import Foundation
import SkilliCore

/// Quicklinks in `~/Library/Application Support/skil.li/quicklinks.json`:
/// the shipped ones until the user changes them in Settings → Launcher.
@MainActor
final class QuicklinkStore {
    let fileURL: URL?
    private(set) var links: [Quicklink]

    static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("skil.li/quicklinks.json")
    }

    /// `nil` keeps them in memory (benchmark, self-test).
    init(fileURL: URL?) {
        self.fileURL = fileURL
        links = fileURL.flatMap { try? JSONDecoder().decode([Quicklink].self, from: Data(contentsOf: $0)) } ?? Quicklink.defaults
    }

    func save(_ link: Quicklink) {
        if let index = links.firstIndex(where: { $0.id == link.id }) { links[index] = link } else { links.append(link) }
        write()
    }

    /// Gone at once; what ⌘Z puts back where it was (`restore`).
    @discardableResult
    func delete(_ id: UUID) -> RemovedElement<Quicklink>? {
        let removed = RemovedElement.take(id, from: &links)
        write()
        return removed
    }

    func restore(_ removed: RemovedElement<Quicklink>) {
        guard removed.putBack(into: &links) else { return }
        write()
    }

    /// Quicklinks another app's file brings (`ImportCenter`), after the
    /// user's own, all of them or none; one whose address came here
    /// meanwhile is left out. Returns those added.
    func add(_ new: [Quicklink]) throws -> [Quicklink] {
        let before = links
        var addresses = Set(links.map(\.url))
        let added = new.filter { addresses.insert($0.url).inserted }
        guard !added.isEmpty else { return [] }
        links += added
        do {
            try writeOrThrow()
        } catch {
            links = before
            throw error
        }
        return added
    }

    /// Those `add` brought gone again (⌘Z on an import), but for the ones
    /// changed since and those `inUse` names: all of these or, when the
    /// file cannot be written, none. Returns how many stay.
    func takeBack(_ added: [Quicklink], inUse: Set<UUID> = []) throws -> (gone: Int, kept: Int) {
        let before = links
        let here = Dictionary(links.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var gone = Set<UUID>()
        var kept = 0
        for link in added {
            guard let now = here[link.id] else { continue }
            if now == link, !inUse.contains(link.id) { gone.insert(link.id) } else { kept += 1 }
        }
        guard !gone.isEmpty else { return (0, kept) }
        links.removeAll { gone.contains($0.id) }
        do {
            try writeOrThrow()
        } catch {
            links = before
            throw error
        }
        return (gone.count, kept)
    }

    func resetToDefaults() {
        links = Quicklink.defaults
        write()
    }

    private func write() {
        try? writeOrThrow()
    }

    private func writeOrThrow() throws {
        guard let fileURL else { return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(links).write(to: fileURL, options: .atomic)
    }
}
