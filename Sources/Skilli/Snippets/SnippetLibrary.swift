import Foundation
import SkilliCore

/// Snippets as files in `~/Library/Application Support/skil.li/snippets`,
/// one Markdown file each: editable in Settings or any editor, read again
/// when the folder changes.
final class SnippetLibrary: @unchecked Sendable {
    let folder: URL?
    private let lock = NSLock()
    private var cache: [Snippet] = []
    /// Each snippet file's date, read with the folder.
    private var dates: [String: Date] = [:]
    private var stamp: Date?

    /// Shown once, so the feature explains itself: ";date" types the date.
    static let examples = [
        Snippet(id: "todays-date", name: "Today's Date", keyword: ";date", text: "{date}")
    ]

    static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("skil.li/snippets", isDirectory: true)
    }

    private let files: Files

    /// `nil` keeps nothing on disk (benchmark).
    init(folder: URL?, files: Files = Files()) {
        self.folder = folder
        self.files = files
        guard let folder, !FileManager.default.fileExists(atPath: folder.path) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for example in Self.examples { write(example) }
    }

    /// By name. Cheap: the folder is read again only when it changed.
    var all: [Snippet] {
        lock.lock()
        defer { lock.unlock() }
        guard let folder else { return cache }
        let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if modified != stamp || stamp == nil {
            stamp = modified
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            var dates: [String: Date] = [:]
            cache = files.filter { $0.pathExtension == "md" }.compactMap { url in
                let id = url.deletingPathExtension().lastPathComponent
                dates[id] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return (try? String(contentsOf: url, encoding: .utf8)).map { Snippet(id: id, parsing: $0) }
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self.dates = dates
        }
        return cache
    }

    func snippet(_ id: String) -> Snippet? {
        all.first { $0.id == id }
    }

    /// When its file last changed, as the folder was last read (nothing
    /// read here: Search Snippets' preview asks on every row).
    func modified(_ id: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return dates[id]
    }

    /// A new snippet gets a file name from its name, unique in the folder.
    func save(_ snippet: Snippet) -> Snippet {
        var snippet = snippet
        if snippet.id.isEmpty {
            let base = Snippet.fileID(for: snippet.name)
            var id = base
            var number = 2
            while all.contains(where: { $0.id == id }) {
                id = "\(base)-\(number)"
                number += 1
            }
            snippet.id = id
        }
        write(snippet)
        invalidate()
        return snippet
    }

    /// The files an import writes and takes back: the tests make them fail.
    struct Files: Sendable {
        /// A file that was not there, whole or not at all.
        var create: @Sendable (Data, URL) throws -> Void = Files.create
        var read: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
        var remove: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

        /// Written under another name (never read: not a `.md`), then given
        /// its own, unless a file has it.
        private static func create(_ data: Data, at url: URL) throws {
            let draft = url.deletingLastPathComponent().appendingPathComponent(".import-\(UUID().uuidString)")
            do {
                try data.write(to: draft)
                guard renamex_np(draft.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                if (try? FileManager.default.removeItem(at: draft)) == nil, FileManager.default.fileExists(atPath: draft.path) {
                    Log.actions.error("Snippets: a draft of an import could not be removed")
                }
                throw error
            }
        }
    }

    /// An `add` that stopped, and could not take back all it had written.
    struct Unfinished: Error {
        let cause: any Error
        let left: [Snippet]
        /// Why they are still there.
        let problem: any Error
    }

    /// Snippets another app's file brings (`ImportWriter`), each in a file
    /// of its own, all of them or none: one that cannot be written takes
    /// back those before it (`Unfinished` when that fails too). No file is
    /// written over, and a keyword used here meanwhile keeps its snippet:
    /// the new one is left out. Returns them as written, their ids given.
    /// Off the main thread.
    func add(_ new: [Snippet]) throws -> [Snippet] {
        let now = all
        var keywords = Set(now.map(\.keyword).filter { !$0.isEmpty })
        var taken = Set(now.map { $0.id.lowercased() })
        if let folder {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // A file there that is not read (another encoding) keeps its name.
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                taken.insert((file as NSString).deletingPathExtension.lowercased())
            }
        }
        defer { invalidate() }
        var added: [Snippet] = []
        // Where each name's numbers are: thousands may share one.
        var numbers: [String: Int] = [:]
        do {
            for var snippet in new where snippet.keyword.isEmpty || keywords.insert(snippet.keyword).inserted {
                let base = Snippet.fileID(for: snippet.name)
                var id = base
                var number = numbers[base] ?? 2
                while !taken.insert(id.lowercased()).inserted {
                    id = "\(base)-\(number)"
                    number += 1
                }
                numbers[base] = number
                snippet.id = id
                if let folder {
                    try files.create(Data(snippet.file.utf8), folder.appendingPathComponent("\(id).md"))
                } else {
                    write(snippet)
                }
                added.append(snippet)
            }
        } catch {
            let back = takeBack(added)
            if let problem = back.problem { throw Unfinished(cause: error, left: back.left, problem: problem) }
            throw error
        }
        return added
    }

    /// What `takeBack` did: the ones gone, how many stay because they are
    /// the user's now, and the ones it could not remove, with the first
    /// reason why.
    struct TakenBack {
        var gone: [Snippet] = []
        var kept = 0
        var left: [Snippet] = []
        var problem: (any Error)?
    }

    /// Those `add` wrote gone again (⌘Z on an import), but for the ones
    /// changed since and those `inUse` names. One that cannot be read or
    /// removed is said, never taken for gone; the others go. Off the main
    /// thread.
    func takeBack(_ added: [Snippet], inUse: Set<String> = []) -> TakenBack {
        var result = TakenBack()
        // One read of the folder tells the ones already gone.
        let here = folder == nil ? Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) : [:]
        for snippet in added {
            do {
                if let folder {
                    let url = folder.appendingPathComponent("\(snippet.id).md")
                    let file: Data
                    do {
                        file = try files.read(url)
                    } catch CocoaError.fileReadNoSuchFile {
                        continue
                    }
                    guard file == Data(snippet.file.utf8), !inUse.contains(snippet.id) else {
                        result.kept += 1
                        continue
                    }
                    try files.remove(url)
                } else {
                    guard let now = here[snippet.id] else { continue }
                    guard now == snippet, !inUse.contains(snippet.id) else {
                        result.kept += 1
                        continue
                    }
                    delete(snippet.id)
                }
                result.gone.append(snippet)
            } catch {
                result.left.append(snippet)
                result.problem = result.problem ?? error
            }
        }
        invalidate()
        return result
    }

    /// What a delete took: the snippet and its file as written, for ⌘Z.
    struct Deleted {
        let snippet: Snippet
        fileprivate let file: Data?
    }

    @discardableResult
    func delete(_ id: String) -> Deleted? {
        let found = snippet(id)
        guard let folder else {
            lock.lock()
            cache.removeAll { $0.id == id }
            lock.unlock()
            return found.map { Deleted(snippet: $0, file: nil) }
        }
        let url = folder.appendingPathComponent("\(id).md")
        let file = try? Data(contentsOf: url)
        try? FileManager.default.removeItem(at: url)
        invalidate()
        return found.map { Deleted(snippet: $0, file: file) }
    }

    /// Back as it was written, under its own name; another snippet that
    /// took that name meanwhile keeps it, this one gets a free one.
    @discardableResult
    func restore(_ deleted: Deleted) -> Snippet {
        guard let folder, let file = deleted.file, snippet(deleted.snippet.id) == nil else {
            var snippet = deleted.snippet
            if self.snippet(snippet.id) != nil { snippet.id = "" }
            return save(snippet)
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? file.write(to: folder.appendingPathComponent("\(deleted.snippet.id).md"), options: .atomic)
        invalidate()
        return deleted.snippet
    }

    private func write(_ snippet: Snippet) {
        guard let folder else {
            lock.lock()
            cache.removeAll { $0.id == snippet.id }
            cache.append(snippet)
            lock.unlock()
            return
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? snippet.file.write(to: folder.appendingPathComponent("\(snippet.id).md"), atomically: true, encoding: .utf8)
    }

    private func invalidate() {
        lock.lock()
        stamp = nil
        lock.unlock()
    }
}
