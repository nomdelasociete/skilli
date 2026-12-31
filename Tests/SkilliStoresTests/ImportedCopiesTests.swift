@testable import SkilliCore
@testable import SkilliStores
import SQLite3
import XCTest

/// The copies an import adds to the clipboard history, and which of them
/// its undo may delete.
final class ImportedCopiesTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("skilli-copies-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? setImages(0o700)
        try FileManager.default.removeItem(at: folder)
    }

    private func setImages(_ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.appendingPathComponent("images").path)
    }

    private func images() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("images").path)
    }

    private func text(_ words: String, pinned: Bool = false) -> ImportPlan.Copy {
        .init(content: .text(words), hash: ImportPlan.hash("text", Data(words.utf8)), appName: "Notes", copiedAt: .now, pinned: pinned, ocr: nil)
    }

    private func picture(_ path: String, _ data: Data) -> ImportPlan.Copy {
        .init(content: .pictureFile(path, size: "1 × 1"), hash: ImportPlan.hash("image", data), appName: nil, copiedAt: .now, pinned: false, ocr: nil)
    }

    private func copied(_ words: String) -> ClipboardStore.NewItem {
        .init(kind: .text, text: words, hash: ImportPlan.hash("text", Data(words.utf8)))
    }

    /// SQLite gives the id of a deleted last row to the next one.
    func testACopyThatTookAnImportedOnesIDStays() throws {
        let store = try ClipboardStore(folder: folder)
        let imported = try store.add(imported: [text("Bonjour Camille")]) { _ in nil }
        let id = try XCTUnwrap(store.search("").first?.id)
        try store.delete(id)
        let new = try store.add(copied("My own words")).item
        XCTAssertEqual(new.id, id, "the case this is about")
        let back = try store.takeBack(imported)
        XCTAssertEqual(back.gone, [])
        XCTAssertEqual(back.kept, 0, "the imported one is gone already")
        XCTAssertEqual(store.search("").map(\.text), ["My own words"])
    }

    /// The same words too: id, hash and count are then all the import's.
    func testTheSameWordsCopiedAnewAreTheUsers() throws {
        let store = try ClipboardStore(folder: folder)
        let imported = try store.add(imported: [text("Bonjour Camille")]) { _ in nil }
        let id = try XCTUnwrap(store.search("").first?.id)
        try store.delete(id)
        XCTAssertEqual(try store.add(copied("Bonjour Camille")).item.id, id)
        let back = try store.takeBack(imported)
        XCTAssertEqual(back.gone, [])
        XCTAssertEqual(back.kept, 1)
        XCTAssertEqual(store.search("").count, 1)
    }

    /// Nor may one import's undo take what a later one brought.
    func testEachImportTakesBackItsOwn() throws {
        let store = try ClipboardStore(folder: folder)
        let first = try store.add(imported: [text("Bonjour Camille")]) { _ in nil }
        try store.delete(XCTUnwrap(store.search("").first?.id))
        let second = try store.add(imported: [text("Bonjour Camille")]) { _ in nil }
        XCTAssertEqual(try store.takeBack(first).gone, [])
        XCTAssertEqual(store.search("").count, 1)
        XCTAssertEqual(try store.takeBack(second).gone.count, 1)
        XCTAssertTrue(store.search("").isEmpty)
    }

    func testCopiedOrPinnedSinceStays() throws {
        let store = try ClipboardStore(folder: folder)
        let imported = try store.add(imported: [text("again"), text("pinned since"), text("pinned there", pinned: true), text("untouched")]) { _ in nil }
        XCTAssertEqual(store.pinned().map(\.text), ["pinned there"])
        _ = try store.add(copied("again"))
        _ = try store.setPinned(true, for: XCTUnwrap(store.search("").first { $0.text == "pinned since" }?.id))
        let back = try store.takeBack(imported)
        XCTAssertEqual(back.gone.count, 2)
        XCTAssertEqual(back.kept, 2)
        XCTAssertEqual(Set(store.search("").map(\.text)), ["again", "pinned since"])
    }

    func testOneAlreadyHereIsNotTheImports() throws {
        let store = try ClipboardStore(folder: folder)
        _ = try store.add(copied("Bonjour Camille"))
        XCTAssertEqual(try store.add(imported: [text("Bonjour Camille")]) { _ in nil }, [])
        XCTAssertEqual(store.search("").count, 1)
    }

    /// A history made before `import_batch`, as an update finds it.
    func testAnOlderHistoryGetsTheColumn() throws {
        _ = try ClipboardStore(folder: folder).add(copied("From before"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("history.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE items DROP COLUMN import_batch;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        for _ in 0 ..< 2 {
            let store = try ClipboardStore(folder: folder)
            let imported = try store.add(imported: [text("Bonjour Camille")]) { _ in nil }
            XCTAssertEqual(try store.takeBack(imported).gone.count, 1)
            XCTAssertEqual(store.search("").map(\.text), ["From before"])
        }
    }

    // MARK: - Pictures

    func testAPictureChangedSinceTheReviewStaysOut() throws {
        let store = try ClipboardStore(folder: folder)
        let imported = try store.add(imported: [picture("a", Data("a".utf8)), picture("b", Data("b".utf8))]) { path in
            Data((path == "a" ? "a" : "other").utf8)
        }
        XCTAssertEqual(imported.count, 1)
        XCTAssertEqual(try images().count, 1)
        XCTAssertEqual(try store.takeBack(imported).gone.count, 1)
        XCTAssertEqual(try images(), [])
    }

    func testAPictureThatCannotBeRemovedIsTriedAgain() throws {
        let store = try ClipboardStore(folder: folder)
        let imported = try store.add(imported: [picture("a", Data("a".utf8))]) { Data($0.utf8) }
        try setImages(0o500)
        let back = try store.takeBack(imported)
        XCTAssertEqual(back.gone.count, 1)
        XCTAssertEqual(back.left, imported)
        XCTAssertNotNil(back.problem)
        try setImages(0o700)
        let again = try store.takeBack(back.left)
        XCTAssertTrue(again.left.isEmpty)
        XCTAssertNil(again.problem)
        XCTAssertEqual(try images(), [])
    }

    func testAnImportThatStopsSaysThePicturesItLeft() throws {
        let store = try ClipboardStore(folder: folder)
        let images = folder.appendingPathComponent("images").path
        // The folder refuses everything from the second picture on: neither
        // written, nor the first one removed.
        XCTAssertThrowsError(try store.add(imported: [picture("a", Data("a".utf8)), picture("b", Data("b".utf8))]) { path in
            if path == "b" { try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: images) }
            return Data(path.utf8)
        }) { error in
            guard let error = error as? ClipboardStore.Unfinished else { return XCTFail("\(error)") }
            XCTAssertEqual(error.left.map(\.hash), [ImportPlan.hash("image", Data("a".utf8))])
            try? setImages(0o700)
            XCTAssertEqual(try? store.takeBack(error.left).left, [])
        }
        XCTAssertEqual(try self.images(), [])
        XCTAssertTrue(store.search("").isEmpty)
    }
}
