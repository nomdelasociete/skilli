import Foundation
import SkilliCore

/// One generation of the history. Background image and network jobs keep
/// this instance. Once retired they cannot write into its replacement.
final class ClipboardArchive: @unchecked Sendable {
    typealias Kind = ClipboardEncryption.Kind
    let folder: URL
    let cipher: ClipboardEncryption?
    var encrypted: Bool { cipher != nil }
    // Two processes must never load independent writable copies of
    // the same encrypted database or migrate across a live SQLite writer.
    private var lease: FileHandle?
    private let gate = NSLock()
    private var retired = false
    private var failure: ClipboardProtectionError?
    private var damaged: Set<URL> = []
    private var generation = 0
    private let manager = FileManager.default
    private static func stage(for folder: URL) -> URL {
        folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent)-conversion", isDirectory: true)
    }
    private var stage: URL { Self.stage(for: folder) }
    private var marker: URL { folder.appendingPathComponent(".conversion") }
    private enum Role: String { case source, scratch }

    /// The original folder moves to the staging path at the swap. It
    /// stays there until the replacement database has actually opened.
    static func hasReadableCopy(_ folder: URL) -> Bool {
        guard protected(folder) else { return false }
        let stage = stage(for: folder)
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent(database).path)
            || (FileManager.default.fileExists(atPath: stage.path) && !protected(stage))
    }

    static let database = "history.sqlite"

    static func protected(_ folder: URL) -> Bool {
        ["history.sqlite.enc", ".encrypted", "history.sqlite.enc.tmp"].contains {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    private static func acquire(_ folder: URL) throws -> FileHandle {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(.EACCES) }
        let lease = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw ClipboardProtectionError.busy }
        return lease
    }

    private static func role(in folder: URL) throws -> Role? {
        let marker = folder.appendingPathComponent(".conversion")
        guard FileManager.default.fileExists(atPath: marker.path) else { return nil }
        guard let role = Role(rawValue: try String(contentsOf: marker, encoding: .utf8))
        else { throw ClipboardProtectionError.incomplete }
        return role
    }

    convenience init(opening folder: URL, provider: (any ClipboardKeyProvider)?) throws {
        let lease = try Self.acquire(folder)
        let manager = FileManager.default
        let marker = folder.appendingPathComponent(".conversion")
        let stage = Self.stage(for: folder)
        // Before the swap the scratch copy is expendable. Remove it even
        // when Keychain is locked, especially while turning encryption off.
        let role = try Self.role(in: folder)
        if manager.fileExists(atPath: stage.path) {
            // The stage marker can be absent while the empty scratch
            // folder is being made or the old folder is being removed.
            guard let role, try Self.role(in: stage) != role else { throw ClipboardProtectionError.incomplete }
            if role == .source { try manager.removeItem(at: stage) }
        }
        if role == .source { try manager.removeItem(at: marker) }
        var cipher: ClipboardEncryption?
        if Self.protected(folder) {
            guard !manager.fileExists(atPath: folder.appendingPathComponent(Self.database).path)
            else { throw ClipboardProtectionError.conflict }
            guard manager.fileExists(atPath: folder.appendingPathComponent("history.sqlite.enc").path)
            else { throw ClipboardProtectionError.incomplete }
            guard let provider else { throw ClipboardProtectionError.keyMissing }
            cipher = try ClipboardEncryption(provider: provider)
        }
        try self.init(folder: folder, cipher: cipher, lease: lease)
    }

    private init(folder: URL, cipher: ClipboardEncryption?, lease: FileHandle) throws {
        self.folder = folder
        self.cipher = cipher
        self.lease = lease
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        for directory in ["images", "previews"] {
            try manager.createDirectory(at: folder.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
    }

    var problem: ClipboardProtectionError? { gate.withLock { failure } }

    func isDamaged(_ name: String, _ kind: Kind) -> Bool {
        encrypted && gate.withLock { damaged.contains(url(name, kind)) }
    }

    func damagedPreview(_ id: Int64) -> Bool {
        LinkPreviewCache.files(of: id).contains { isDamaged($0, .preview) }
    }

    func retire() {
        gate.withLock { retired = true }
    }

    func release() {
        gate.withLock { lease = nil }
    }

    private func check() throws {
        if let failure { throw failure }
        if retired { throw ClipboardProtectionError.closed }
    }

    func url(_ name: String, _ kind: Kind) -> URL {
        let directory = switch kind {
        case .database: folder
        case .image: folder.appendingPathComponent("images")
        case .preview: folder.appendingPathComponent("previews")
        }
        return directory.appendingPathComponent(encrypted ? name + ".enc" : name)
    }

    private func load(_ name: String, _ kind: Kind) throws -> Data {
        guard !name.contains("/"), name != ".", name != ".." else { throw ClipboardProtectionError.incomplete }
        let file = url(name, kind)
        let bytes = try Data(contentsOf: file)
        guard let cipher else { return bytes }
        return try cipher.open(bytes, kind: kind, basename: file.lastPathComponent)
    }

    func read(_ name: String, _ kind: Kind) throws -> Data {
        try gate.withLock {
            try check()
            do {
                let bytes = try load(name, kind)
                if encrypted { damaged.remove(url(name, kind)) }
                return bytes
            } catch let error as ClipboardProtectionError {
                if kind == .database { failure = error }
                else { damaged.insert(url(name, kind)) }
                throw error
            }
        }
    }

    /// A preview request can finish after Clear History. Check its
    /// generation under the same lock as the write and the clear.
    struct PreviewWriter: Sendable {
        fileprivate let archive: ClipboardArchive
        fileprivate let generation: Int

        func write(_ data: Data, _ name: String) throws {
            try archive.write(data, name, .preview, generation: generation)
        }
    }

    func previewWriter() -> PreviewWriter {
        gate.withLock { PreviewWriter(archive: self, generation: generation) }
    }

    func write(_ data: Data, _ name: String, _ kind: Kind, generation: Int? = nil) throws {
        guard !name.contains("/"), name != ".", name != ".." else { throw ClipboardProtectionError.incomplete }
        let file = url(name, kind)
        let bytes = try cipher?.seal(data, kind: kind, basename: file.lastPathComponent) ?? data
        try gate.withLock {
            try check()
            if let generation, generation != self.generation { throw ClipboardProtectionError.closed }
            if encrypted && damaged.contains(file) { throw ClipboardProtectionError.damagedMedia }
            if kind == .database && encrypted {
                let pending = file.appendingPathExtension("tmp")
                try bytes.write(to: pending, options: .atomic)
                guard rename(pending.path, file.path) == 0 else { throw POSIXError(.EIO) }
            } else {
                try bytes.write(to: file, options: .atomic)
            }
        }
    }

    /// Imports need to report failed deletions so Undo can retry them.
    func remove(_ name: String, _ kind: Kind) throws {
        try gate.withLock {
            try check()
            guard !name.contains("/"), name != ".", name != ".." else { throw ClipboardProtectionError.incomplete }
            let file = url(name, kind)
            do { try manager.removeItem(at: file) }
            catch CocoaError.fileNoSuchFile {}
            damaged.remove(file)
        }
    }

    /// Clear is deliberately independent of the media naming convention.
    /// Attempt all removals even if one of them fails, then report it.
    func clearMedia() throws {
        try gate.withLock {
            try check()
            generation += 1
            var firstError: Error?
            for directory in ["images", "previews"] {
                do {
                    let root = folder.appendingPathComponent(directory)
                    guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
                    else { throw ClipboardProtectionError.incomplete }
                    for entry in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                        do {
                            try manager.removeItem(at: entry)
                            damaged.remove(entry)
                        } catch { firstError = firstError ?? error }
                    }
                } catch { firstError = firstError ?? error }
            }
            if let firstError { throw firstError }
            damaged.removeAll()
        }
    }

    func names(_ kind: Kind) throws -> [String] {
        let directory = url("file", kind).deletingLastPathComponent()
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        return try files.compactMap { file in
            let name = file.lastPathComponent
            guard !name.hasPrefix("."), try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            guard name.hasSuffix(".enc") == encrypted else { throw ClipboardProtectionError.incomplete }
            return encrypted ? String(name.dropLast(4)) : name
        }
    }

    /// The live folder is always authoritative. A marker travels with each
    /// side of the swap. Only clean up after the live database has opened.
    func recover() throws {
        guard manager.fileExists(atPath: marker.path) else {
            if manager.fileExists(atPath: stage.path) { throw ClipboardProtectionError.incomplete }
            return
        }
        if manager.fileExists(atPath: stage.path) {
            try manager.removeItem(at: stage)
        }
        try manager.removeItem(at: marker)
    }

    /// Called after closing SQLite and retiring all writers. Until the
    /// atomic swap even an out-of-space failure leaves the source intact.
    func convert(snapshot: Data, to target: ClipboardEncryption?, checkpoint: (Bool) throws -> Void) throws {
        guard !manager.fileExists(atPath: stage.path) else { throw ClipboardProtectionError.incomplete }
        let known: Set<String> = [Self.database, "history.sqlite-wal", "history.sqlite-shm", "history.sqlite-journal",
                                  "history.sqlite.enc", "history.sqlite.enc.tmp", ".encrypted", ".DS_Store", "images", "previews"]
        guard try Set(manager.contentsOfDirectory(atPath: folder.path)).isSubset(of: known) else {
            throw ClipboardProtectionError.incomplete
        }
        try Data(Role.source.rawValue.utf8).write(to: marker, options: .atomic)
        // A real I/O or authentication failure rolls the scratch copy
        // back immediately. A simulated process exit leaves it for recover().
        var interrupted = false
        defer { if !interrupted { try? recover() } }
        let next = try ClipboardArchive(folder: stage, cipher: target, lease: Self.acquire(stage))
        defer { next.release() }
        try Data(Role.scratch.rawValue.utf8).write(to: next.marker, options: .atomic)
        if next.encrypted { try Data().write(to: stage.appendingPathComponent(".encrypted")) }
        func copy(_ data: Data, _ name: String, _ kind: Kind) throws {
            try next.write(data, name, kind)
            guard try next.read(name, kind) == data else { throw ClipboardProtectionError.authentication }
        }
        try copy(snapshot, Self.database, .database)
        interrupted = true
        try checkpoint(false)
        interrupted = false
        for kind in [Kind.image, .preview] {
            for name in try names(kind) {
                try autoreleasepool {
                    let data: Data
                    do { data = try load(name, kind) }
                    catch ClipboardProtectionError.authentication { throw ClipboardProtectionError.damagedMedia }
                    try copy(data, name, kind)
                }
            }
        }
        guard renameatx_np(AT_FDCWD, folder.path, AT_FDCWD, stage.path, UInt32(RENAME_SWAP)) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        interrupted = true
        try checkpoint(true)
        // The next live store removes the source only after opening the
        // swapped database, including on an uninterrupted conversion.
    }
}
