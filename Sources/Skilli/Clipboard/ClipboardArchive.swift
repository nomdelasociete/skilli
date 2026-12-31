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
    private let manager = FileManager.default
    private var stage: URL {
        folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent)-conversion", isDirectory: true)
    }
    private var marker: URL { folder.appendingPathComponent(".conversion") }
    static let database = "history.sqlite"

    static func protected(_ folder: URL) -> Bool {
        ["history.sqlite.enc", ".encrypted", "history.sqlite.enc.tmp"].contains {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    init(folder: URL, cipher: ClipboardEncryption?) throws {
        self.folder = folder
        self.cipher = cipher
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(.EACCES) }
        lease = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw ClipboardProtectionError.busy }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        for directory in ["images", "previews"] {
            try manager.createDirectory(at: folder.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
    }

    var problem: ClipboardProtectionError? { gate.withLock { failure } }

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
            do { return try load(name, kind) }
            catch let error as ClipboardProtectionError {
                failure = error
                throw error
            }
        }
    }

    func write(_ data: Data, _ name: String, _ kind: Kind) throws {
        guard !name.contains("/"), name != ".", name != ".." else { throw ClipboardProtectionError.incomplete }
        let file = url(name, kind)
        let bytes = try cipher?.seal(data, kind: kind, basename: file.lastPathComponent) ?? data
        try gate.withLock {
            try check()
            if kind == .database && encrypted {
                let pending = file.appendingPathExtension("tmp")
                try bytes.write(to: pending, options: .atomic)
                guard rename(pending.path, file.path) == 0 else { throw POSIXError(.EIO) }
            } else {
                try bytes.write(to: file, options: .atomic)
            }
        }
    }

    func remove(_ name: String, _ kind: Kind) {
        gate.withLock {
            guard !retired, failure == nil, !name.contains("/"), name != ".", name != ".." else { return }
            try? manager.removeItem(at: url(name, kind))
        }
    }

    func names(_ kind: Kind) throws -> [String] {
        let directory = url("file", kind).deletingLastPathComponent()
        return try manager.contentsOfDirectory(atPath: directory.path).map { name in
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
        try Data().write(to: marker)
        // A real I/O or authentication failure rolls the scratch copy
        // back immediately. A simulated process exit leaves it for recover().
        var interrupted = false
        defer { if !interrupted { try? recover() } }
        let next = try ClipboardArchive(folder: stage, cipher: target)
        defer { next.release() }
        try Data().write(to: next.marker)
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
                    guard try url(name, kind).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                    else { throw ClipboardProtectionError.incomplete }
                    try copy(load(name, kind), name, kind)
                }
            }
        }
        guard renameatx_np(AT_FDCWD, folder.path, AT_FDCWD, stage.path, UInt32(RENAME_SWAP)) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        interrupted = true
        try checkpoint(true)
        try recover()
    }
}
