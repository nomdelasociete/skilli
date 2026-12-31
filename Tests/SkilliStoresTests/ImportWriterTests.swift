@testable import SkilliCore
@testable import SkilliStores
import SQLite3
import XCTest

/// An import written in the app's real stores, in a folder of the test's
/// own, and taken back; each store made to fail in turn.
@MainActor
final class ImportWriterTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var snippetsFolder: URL { folder.appendingPathComponent("snippets", isDirectory: true) }
    private var quicklinksFolder: URL { folder.appendingPathComponent("launcher", isDirectory: true) }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("skilli-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for path in ["launcher", "history/images"] { try? allow(0o700, folder.appendingPathComponent(path)) }
        try FileManager.default.removeItem(at: folder)
    }

    private struct Fault: LocalizedError {
        let errorDescription: String?
    }

    /// Turned on and off while the stores work on their own threads.
    private final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        private var calls = 0
        var isOn: Bool {
            get { lock.withLock { on } }
            set { lock.withLock { on = newValue } }
        }

        func count() -> Int {
            lock.withLock {
                calls += 1
                return calls
            }
        }
    }

    private struct Stores {
        let snippets: SnippetLibrary
        let quicklinks: QuicklinkStore
        let store: ClipboardStore
        @MainActor var writer: ImportWriter { ImportWriter(snippets: snippets, quicklinks: quicklinks, store: store) }
    }

    private func stores(files: SnippetLibrary.Files = .init()) throws -> Stores {
        try Stores(snippets: SnippetLibrary(folder: snippetsFolder, files: files),
                   quicklinks: QuicklinkStore(fileURL: quicklinksFolder.appendingPathComponent("quicklinks.json")),
                   store: ClipboardStore(folder: folder.appendingPathComponent("history", isDirectory: true)))
    }

    private func plan(snippets: Int = 3, links: Int = 2, copies: Int = 2) -> ImportPlan {
        ImportPlan(ImportContents(source: .raycast,
                                  snippets: (0 ..< snippets).map { .init(name: "Note \($0)", keyword: ";n\($0)", text: "Text \($0)") },
                                  links: (0 ..< links).map { .init(name: "Page \($0)", link: "https://example.com/\($0)") },
                                  copies: (0 ..< copies).map { .init(title: "Copy \($0)", content: .text("Copy \($0)"), copiedAt: .now) }),
                   into: .init())
    }

    private func allow(_ mode: Int, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: snippetsFolder.path).sorted()
    }

    /// Another connection to the history: how a test makes a write fail.
    private func sql(_ statement: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(folder.appendingPathComponent("history/history.sqlite").path, &db) == SQLITE_OK,
              sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
            throw Fault(errorDescription: db.map { String(cString: sqlite3_errmsg($0)) })
        }
    }

    private func stopped(_ writer: ImportWriter, _ plan: ImportPlan) async -> ImportWriter.Stopped? {
        do {
            _ = try await writer.write(plan) { _ in nil }
            XCTFail("written")
            return nil
        } catch {
            XCTAssertTrue(error is ImportWriter.Stopped, "\(error)")
            return error as? ImportWriter.Stopped
        }
    }

    // MARK: - Whole

    func testWrittenThenTakenBack() async throws {
        let stores = try stores()
        let before = (stores.snippets.all.count, stores.quicklinks.links)
        let batch = try await stores.writer.write(plan()) { _ in nil }
        XCTAssertEqual(batch.summary, "3 snippets, 2 quicklinks and 2 copies")
        XCTAssertEqual(stores.snippets.all.count, before.0 + 3)
        XCTAssertEqual(stores.store.search("").count, 2)
        let back = await stores.writer.takeBack(batch)
        XCTAssertNil(back.kept)
        XCTAssertNil(back.problem)
        XCTAssertTrue(back.left.isEmpty)
        XCTAssertEqual(back.goneCopies.count, 2)
        XCTAssertEqual(stores.snippets.all.count, before.0)
        XCTAssertEqual(stores.quicklinks.links, before.1)
        XCTAssertTrue(stores.store.search("").isEmpty)
        XCTAssertEqual(try files(), ["todays-date.md"], "no draft left")
    }

    func testWhatIsTheUsersNowStays() async throws {
        let stores = try stores()
        let batch = try await stores.writer.write(plan()) { _ in nil }
        var changed = batch.snippets[0]
        changed.text = "Mine now"
        _ = stores.snippets.save(changed)
        let back = await stores.writer.takeBack(batch, snippetsInUse: [batch.snippets[1].id], quicklinksInUse: [batch.quicklinks[0].id])
        XCTAssertEqual(back.kept, "2 snippets and 1 quicklink")
        XCTAssertTrue(back.left.isEmpty, "kept on purpose: not to try again")
        XCTAssertNotNil(stores.snippets.snippet(batch.snippets[0].id))
        XCTAssertNotNil(stores.snippets.snippet(batch.snippets[1].id))
        XCTAssertNil(stores.snippets.snippet(batch.snippets[2].id))
        XCTAssertTrue(stores.quicklinks.links.contains(batch.quicklinks[0]))
        XCTAssertFalse(stores.quicklinks.links.contains(batch.quicklinks[1]))
    }

    func testAFileAlreadyThereIsNeverWrittenOver() async throws {
        let stores = try stores()
        // Not UTF-8: skil.li does not read it, its name is still taken.
        let mine = Data([0xFF, 0xFE, 0x00])
        try mine.write(to: snippetsFolder.appendingPathComponent("note-0.md"))
        let batch = try await stores.writer.write(plan()) { _ in nil }
        XCTAssertEqual(batch.snippets[0].id, "note-0-2")
        XCTAssertEqual(try Data(contentsOf: snippetsFolder.appendingPathComponent("note-0.md")), mine)
        // Not even one that comes between the check and the write.
        XCTAssertThrowsError(try SnippetLibrary.Files().create(Data("x".utf8), snippetsFolder.appendingPathComponent("note-0.md")))
        XCTAssertEqual(try Data(contentsOf: snippetsFolder.appendingPathComponent("note-0.md")), mine)
        XCTAssertFalse(try files().contains { $0.hasPrefix(".import-") })
    }

    // MARK: - Failures

    func testAStoreThatFailsTakesBackTheOthers() async throws {
        let stores = try stores()
        let links = stores.quicklinks.links
        // The last store written: its folder refuses the file.
        try FileManager.default.createDirectory(at: quicklinksFolder, withIntermediateDirectories: true)
        try allow(0o500, quicklinksFolder)
        let error = await stopped(stores.writer, plan())
        XCTAssertEqual(error?.left.isEmpty, true)
        XCTAssertEqual(error?.localizedDescription.hasPrefix("Nothing was imported: "), true)
        XCTAssertEqual(try files(), ["todays-date.md"])
        XCTAssertTrue(stores.store.search("").isEmpty)
        XCTAssertEqual(stores.quicklinks.links, links)
    }

    func testACopyThatFailsKeepsNone() async throws {
        let stores = try stores()
        try sql("CREATE TRIGGER fault BEFORE INSERT ON items WHEN NEW.text = 'Copy 1' BEGIN SELECT RAISE(ABORT, 'no room'); END;")
        let error = await stopped(stores.writer, plan())
        XCTAssertEqual(error?.localizedDescription, "Nothing was imported: Clipboard history: no room.")
        XCTAssertTrue(stores.store.search("").isEmpty)
        XCTAssertEqual(try files(), ["todays-date.md"])
        // The history still works: the transaction ended.
        try sql("DROP TRIGGER fault;")
        _ = try await stores.writer.write(plan()) { _ in nil }
        XCTAssertEqual(stores.store.search("").count, 2)
    }

    func testARollbackThatFailsIsSaidAndTriedAgain() async throws {
        let stuck = Switch()
        let writes = Switch()
        let real = SnippetLibrary.Files()
        var faulty = real
        faulty.create = { data, url in
            guard writes.count() < 3 else { throw Fault(errorDescription: "The disk is full.") }
            try real.create(data, url)
        }
        faulty.remove = { url in
            guard !stuck.isOn || !url.path.hasSuffix("note-1.md") else { throw Fault(errorDescription: "The file is locked.") }
            try real.remove(url)
        }
        let stores = try stores(files: faulty)
        stuck.isOn = true
        let error = await stopped(stores.writer, plan())
        XCTAssertEqual(error?.left.snippets.map(\.id), ["note-1"])
        XCTAssertEqual(error?.left.copies.isEmpty, true, "the copies written before went")
        XCTAssertTrue(stores.store.search("").isEmpty)
        XCTAssertEqual(error?.localizedDescription, "The import stopped: The disk is full. Still here, as it could not be taken back "
            + "(The file is locked.): 1 snippet. Undo beside Last import tries again.")
        XCTAssertEqual(try files(), ["note-1.md", "todays-date.md"])

        let left = try XCTUnwrap(error?.left)
        let still = await stores.writer.takeBack(left)
        XCTAssertEqual(still.problem, "The file is locked.")
        XCTAssertEqual(still.left.snippets, left.snippets)
        stuck.isOn = false
        let back = await stores.writer.takeBack(still.left)
        XCTAssertNil(back.problem)
        XCTAssertTrue(back.left.isEmpty)
        XCTAssertEqual(try files(), ["todays-date.md"])
    }

    func testUndoThatFailsInOneStoreGoesOnInTheOthers() async throws {
        let stores = try stores()
        let batch = try await stores.writer.write(plan()) { _ in nil }
        try sql("CREATE TRIGGER fault BEFORE DELETE ON items WHEN OLD.text = 'Copy 1' BEGIN SELECT RAISE(ABORT, 'busy elsewhere'); END;")
        try allow(0o500, quicklinksFolder)
        let unreadable = snippetsFolder.appendingPathComponent("\(batch.snippets[0].id).md")
        try allow(0, unreadable)
        let back = await stores.writer.takeBack(batch)
        XCTAssertEqual(back.problem, "Clipboard history: busy elsewhere.")
        XCTAssertNil(back.kept, "not read is not kept")
        XCTAssertEqual(back.left.copies, batch.copies, "all the copies or none")
        XCTAssertEqual(back.left.snippets, [batch.snippets[0]])
        XCTAssertEqual(back.left.quicklinks, batch.quicklinks)
        XCTAssertEqual(stores.store.search("").count, 2)
        XCTAssertTrue(stores.quicklinks.links.contains(batch.quicklinks[0]), "the list is what its file says")

        try sql("DROP TRIGGER fault;")
        try allow(0o700, quicklinksFolder)
        try allow(0o600, unreadable)
        let again = await stores.writer.takeBack(back.left)
        XCTAssertNil(again.problem)
        XCTAssertTrue(again.left.isEmpty)
        XCTAssertTrue(stores.store.search("").isEmpty)
        XCTAssertEqual(try files(), ["todays-date.md"])
    }

    // MARK: - Many

    func testUndoOfManyQuicklinksIsQuick() async throws {
        let stores = try stores()
        let before = stores.quicklinks.links
        let batch = try await stores.writer.write(plan(snippets: 0, links: 20_000, copies: 0)) { _ in nil }
        XCTAssertEqual(batch.quicklinks.count, 20_000)
        // One pass over the list. Each link looked for in it took minutes.
        let start = ContinuousClock.now
        let back = await stores.writer.takeBack(batch)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertNil(back.problem)
        XCTAssertEqual(stores.quicklinks.links, before)
    }
}
