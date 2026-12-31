@testable import SkilliStores
import CoreML
import CoreText
import CryptoKit
import ImageIO
import Vision
@testable import SkilliCore
import SQLite3
import XCTest

final class ClipboardEncryptionTests: XCTestCase {
    private struct Key: ClipboardKeyProvider {
        var value: SymmetricKey? = SymmetricKey(size: .bits256)
        var locked = false

        func key(createIfMissing: Bool) throws -> SymmetricKey {
            if locked { throw ClipboardProtectionError.keyUnavailable }
            if let value { return value }
            if createIfMissing { return SymmetricKey(size: .bits256) }
            throw ClipboardProtectionError.keyMissing
        }
    }

    private let key = Key()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var folder: URL { root.appendingPathComponent("Clipboard", isDirectory: true) }
    private var database: URL { folder.appendingPathComponent("history.sqlite.enc") }
    private let image = Data("a private picture".utf8)
    private let preview = Data("a private preview".utf8)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testEnvelope() throws {
        let cipher = try ClipboardEncryption(provider: key)
        for kind in [ClipboardEncryption.Kind.database, .image, .preview] {
            for data in [Data(), image] {
                let box = try cipher.seal(data, kind: kind, basename: "a.enc")
                XCTAssertEqual(box.prefix(8), Data("SKCE1\0".utf8) + Data([kind.rawValue, 0]))
                XCTAssertEqual(box.count, data.count + 36)
                XCTAssertEqual(try cipher.open(box, kind: kind, basename: "a.enc"), data)
                let other = try cipher.seal(data, kind: kind, basename: "a.enc")
                XCTAssertNotEqual(box[8..<20], other[8..<20])
            }
        }
        XCTAssertThrowsError(try ClipboardEncryption(provider: Key(value: SymmetricKey(size: .bits128))))
    }

    func testAuthenticationBindsHeaderNonceContentTagKindAndBasename() throws {
        let cipher = try ClipboardEncryption(provider: key)
        let box = try cipher.seal(image, kind: .image, basename: "a.enc")
        for index in box.indices {
            var damaged = box
            damaged[index] ^= 1
            XCTAssertThrowsError(try cipher.open(damaged, kind: .image, basename: "a.enc"))
        }
        for size in [0, 7, 8, 35, box.count - 1] {
            XCTAssertThrowsError(try cipher.open(box.prefix(size), kind: .image, basename: "a.enc"))
        }
        XCTAssertThrowsError(try cipher.open(box, kind: .preview, basename: "a.enc"))
        XCTAssertThrowsError(try cipher.open(box, kind: .image, basename: "b.enc"))
        XCTAssertThrowsError(try ClipboardEncryption(provider: Key()).open(box, kind: .image, basename: "a.enc"))
    }

    private func seeded() throws -> ClipboardStore {
        let store = try ClipboardStore(folder: folder)
        try store.add(.init(kind: .text, text: "Réunion tomorrow", hash: "text"))
        let item = try store.add(.init(kind: .image, text: "", imageData: image, hash: "picture")).item
        try store.setOCR("Seaside lighthouse", for: item.id)
        try store.setTags("landscape", for: item.id)
        try store.setPinned(true, for: item.id)
        try store.files.write(preview, LinkPreviewCache.recordName(item.id), .preview)
        return store
    }

    private func open() throws -> ClipboardStore { try ClipboardStore(folder: folder, provider: key) }

    private func check(_ store: ClipboardStore) throws {
        XCTAssertEqual(store.search("reunion").first?.text, "Réunion tomorrow")
        let item = try XCTUnwrap(store.search("li").first) // two letters always take items_fts
        XCTAssertTrue(item.isPinned)
        XCTAssertEqual(store.imageData(item), image)
        XCTAssertEqual(try store.files.read(LinkPreviewCache.recordName(item.id), .preview), preview)
        XCTAssertEqual(store.search("landscape").first?.id, item.id)
        if store.findsInsideWords { XCTAssertEqual(store.search("house").first?.id, item.id) }
    }

    func testMigrationFTSAndUndoSurviveReopenAndQuit() throws {
        let plain = try seeded()
        try plain.convert(using: key)
        XCTAssertThrowsError(try plain.files.write(preview, "late.json", .preview))
        let store = try open()
        XCTAssertTrue(store.encrypted)
        try check(store)
        XCTAssertNil(store.imageURL(try XCTUnwrap(store.pinned().first)))
        for suffix in ["", "-wal", "-shm", "-journal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("history.sqlite" + suffix).path))
        }
        for directory in [store.imagesFolder, store.previewsFolder] {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                XCTAssertEqual(url.pathExtension, "enc")
                let bytes = try Data(contentsOf: url)
                XCTAssertNil(bytes.range(of: image))
                XCTAssertNil(bytes.range(of: preview))
            }
        }
        let forgotten = try XCTUnwrap(store.forget(2))
        XCTAssertEqual(store.count, 1)
        try store.restore(forgotten)
        try store.add(.init(kind: .text, text: "Café", hash: "coffee"))
        try store.flush()
        XCTAssertNil(try Data(contentsOf: database).range(of: Data("lighthouse".utf8)))
        try store.setOCR("Seaside lighthouse harbour", for: 2)
        try store.close() // before the debounce fires
        let again = try open()
        try check(again)
        XCTAssertEqual(again.search("ha").first?.id, 2)
        XCTAssertEqual(again.search("cafe").count, 1)
        try again.convert(using: key)
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        let clear = try ClipboardStore(folder: folder)
        XCTAssertFalse(clear.encrypted)
        try check(clear)
        XCTAssertEqual(clear.count, 3)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(clear.imageURL(clear.pinned()[0]))), image)
    }

    func testNoFallbackEvenIfKeyMissingLockedWrongOrDatabaseDamaged() throws {
        try seeded().convert(using: key)
        let bytes = try Data(contentsOf: database)
        for unavailable in [Key(value: nil), Key(locked: true), Key()] {
            XCTAssertThrowsError(try ClipboardStore(folder: folder, provider: unavailable))
            XCTAssertEqual(try Data(contentsOf: database), bytes)
        }
        XCTAssertThrowsError(try ClipboardStore(folder: folder))
        let unlocked = try open()
        XCTAssertThrowsError(try unlocked.convert(using: Key(locked: true)))
        XCTAssertThrowsError(try unlocked.convert(using: Key()))
        try unlocked.close()
        var damaged = bytes
        damaged[20] ^= 1
        try damaged.write(to: database)
        XCTAssertThrowsError(try open())
        XCTAssertEqual(try Data(contentsOf: database), damaged)
        try FileManager.default.removeItem(at: database)
        XCTAssertThrowsError(try open()) // the mode marker still requires encryption
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("history.sqlite").path))
    }

    func testInterruptionBeforeAndAfterSwapInBothDirections() throws {
        struct Interrupted: Error {}
        var store = try seeded()
        for _ in 0..<2 {
            for afterSwap in [false, true] {
                let encrypted = store.encrypted
                XCTAssertThrowsError(try store.convert(using: key) { swapped in
                    if swapped == afterSwap { throw Interrupted() }
                })
                store = try open()
                XCTAssertEqual(store.encrypted, afterSwap ? !encrypted : encrypted)
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".Clipboard-conversion").path))
                try check(store)
            }
        }
    }

    @MainActor
    func testVisionReadsStoredPNGInMemoryAndSearchFindsItsWords() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 900, height: 180, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 180))
        let font = CTFontCreateWithName("Helvetica" as CFString, 78, nil)
        let line = NSAttributedString(string: "Seaside lighthouse",
                                      attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        context.textPosition = CGPoint(x: 36, y: 62)
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try ClipboardStore(folder: folder).convert(using: key)
        let store = try open()
        let item = try store.add(.init(kind: .image, text: "", imageData: png as Data, hash: "png")).item
        let bytes = try XCTUnwrap(store.imageData(item))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // The same Vision request on CI hosts without a Neural Engine.
        var request = RecognizeTextRequest()
        request.recognitionLevel = .fast
        for (stage, devices) in request.supportedComputeStageDevices {
            for case let .cpu(cpu) in devices { request.setComputeDevice(.cpu(cpu), for: stage) }
        }
        let observations = try await request.perform(on: image)
        let words = observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        try store.setOCR(words, for: item.id)
        try store.close()
        XCTAssertEqual(try open().search("lighthouse").first?.id, item.id)
    }

    func testConcurrentWriterCannotReplaceSnapshotAndFailedSaveIsRetryable() throws {
        try seeded().convert(using: key)
        let store = try open()
        XCTAssertThrowsError(try open())
        let old = try Data(contentsOf: database)
        let temporary = database.appendingPathExtension("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        try store.add(.init(kind: .text, text: "pending", hash: "pending"))
        XCTAssertThrowsError(try store.flush())
        XCTAssertNotNil(store.problem)
        XCTAssertEqual(try Data(contentsOf: database), old)
        try FileManager.default.removeItem(at: temporary)
        try store.close()
        XCTAssertEqual(try open().search("pending").count, 1)
    }

    private var stage: URL { root.appendingPathComponent(".Clipboard-conversion") }

    func testEncryptedImportAndUndoAcrossReopen() throws {
        try ClipboardStore(folder: folder).convert(using: key)
        let store = try open()
        let picture = ImportPlan.Copy(content: .pictureFile("picture.png", size: "1 × 1"),
                                      hash: ImportPlan.hash("image", image), appName: nil, copiedAt: .now,
                                      pinned: false, ocr: "Imported lighthouse")
        let batch = try store.add(imported: [picture]) { _ in image }
        let item = try XCTUnwrap(store.search("lighthouse").first)
        let name = try XCTUnwrap(item.image)
        let encrypted = store.files.url(name, .image)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.imagesFolder.path), [name + ".enc"])
        XCTAssertNil(try Data(contentsOf: encrypted).range(of: image))
        try store.close()

        let reopened = try open()
        XCTAssertEqual(reopened.imageData(try XCTUnwrap(reopened.search("lighthouse").first)), image)
        let back = try reopened.takeBack(batch)
        XCTAssertEqual(back.gone, [item.id])
        XCTAssertTrue(back.left.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: encrypted.path))
        try reopened.close()
        XCTAssertEqual(try open().count, 0)
    }

    func testClearReclaimsSQLitePagesWhenMediaCleanupFails() throws {
        let store = try ClipboardStore(folder: folder)
        let words = String(repeating: "private ", count: 10_000)
        try store.add(.init(kind: .text, text: words, hash: "large"))
        // A missing media folder forces an error even under elevated permissions.
        try FileManager.default.removeItem(at: store.previewsFolder)
        XCTAssertThrowsError(try store.clear())
        XCTAssertEqual(store.count, 0)
        try store.close()

        var db: OpaquePointer?
        let path = folder.appendingPathComponent("history.sqlite").path
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA freelist_count", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 0)
    }

    func testClearRemovesAllMediaIncludingUnexpectedEntries() throws {
        try seeded().convert(using: key)
        let store = try open()
        for directory in [store.imagesFolder, store.previewsFolder] {
            for name in [".DS_Store", "unrecognized"] {
                try Data("stray".utf8).write(to: directory.appendingPathComponent(name))
            }
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("extra"), withIntermediateDirectories: false)
        }
        try store.clear()
        for directory in [store.imagesFolder, store.previewsFolder] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
        try store.close()
        XCTAssertEqual(try open().count, 0)
    }

    func testLatePreviewCannotRecreateFilesAfterClear() throws {
        try seeded().convert(using: key)
        let store = try open()
        let old = store.files.previewWriter()
        try store.clear()
        XCTAssertThrowsError(try old.write(preview, "2.json"))
        XCTAssertEqual(try store.files.names(.preview), [])
        try store.files.previewWriter().write(preview, "2.json")
        XCTAssertEqual(try store.files.read("2.json", .preview), preview)
    }

    func testFinderMetadataDoesNotBlockSweepOrConversion() throws {
        var store = try seeded()
        for _ in 0..<2 {
            for directory in [store.imagesFolder, store.previewsFolder] {
                try Data().write(to: directory.appendingPathComponent(".DS_Store"))
            }
            try store.files.write(preview, "99.json", .preview)
            store.sweepPreviews()
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.files.url("99.json", .preview).path))
            try store.convert(using: key)
            store = try open()
            try check(store)
        }
        XCTAssertFalse(store.encrypted)
    }

    func testDamagedPreviewCannotBeOverwrittenButHistoryRemainsUsable() throws {
        try seeded().convert(using: key)
        let store = try open()
        let url = store.files.url("2.json", .preview)
        let damaged = Data("invalid".utf8)
        try damaged.write(to: url)
        XCTAssertThrowsError(try store.files.read("2.json", .preview))
        XCTAssertTrue(store.files.damagedPreview(2))
        XCTAssertNil(store.problem)
        XCTAssertThrowsError(try store.files.write(preview, "2.json", .preview))
        try store.files.write(preview, "1.json", .preview)
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        XCTAssertThrowsError(try store.convert(using: key)) { error in
            guard case ClipboardProtectionError.damagedMedia = error else { return XCTFail("Expected damaged media") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        let reopened = try open()
        XCTAssertThrowsError(try reopened.files.read("2.json", .preview))
        try reopened.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try reopened.close()
        XCTAssertEqual(try open().count, 0)
    }

    func testDamagedPictureDoesNotBlockPendingDatabaseSaveOrDeletion() throws {
        try seeded().convert(using: key)
        let store = try open()
        let item = try XCTUnwrap(store.pinned().first)
        let name = try XCTUnwrap(item.image)
        let file = store.files.url(name, .image)
        let damaged = Data("damaged picture".utf8)
        try damaged.write(to: file)
        try store.add(.init(kind: .text, text: "pending", hash: "pending"))
        XCTAssertNil(store.imageData(item))
        XCTAssertTrue(store.files.isDamaged(name, .image))
        XCTAssertNil(store.problem)
        try store.setPinned(true, for: 1)
        try store.close()
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        let reopened = try open()
        XCTAssertEqual(reopened.search("pending").count, 1)
        XCTAssertEqual(reopened.pinned().count, 2)
        XCTAssertNil(reopened.imageData(item))
        XCTAssertNotNil(try reopened.forget(item.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try reopened.close()
        XCTAssertEqual(try open().count, 2)
    }

    func testLockedAfterInterruptedDisableDiscardsReadableScratchBeforeKeyLookup() throws {
        struct Interrupted: Error {}
        try seeded().convert(using: key)
        let store = try open()
        let bytes = try Data(contentsOf: database)
        XCTAssertThrowsError(try store.convert(using: key) { swapped in
            if !swapped { throw Interrupted() }
        })
        XCTAssertTrue(ClipboardArchive.hasReadableCopy(folder))
        XCTAssertThrowsError(try ClipboardStore(folder: folder, provider: Key(locked: true))) { error in
            guard case ClipboardProtectionError.keyUnavailable = error else { return XCTFail("Expected locked key") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertFalse(ClipboardArchive.hasReadableCopy(folder))
        XCTAssertEqual(try Data(contentsOf: database), bytes)
        try check(open())
    }

    func testLockedAfterEnablingSwapKeepsAndReportsSourceUntilDatabaseOpens() throws {
        struct Interrupted: Error {}
        XCTAssertThrowsError(try seeded().convert(using: key) { swapped in
            if swapped { throw Interrupted() }
        })
        let original = stage.appendingPathComponent("history.sqlite")
        let bytes = try Data(contentsOf: original)
        for unavailable in [Key(locked: true), Key(value: nil), Key()] {
            XCTAssertThrowsError(try ClipboardStore(folder: folder, provider: unavailable))
            XCTAssertTrue(ClipboardArchive.hasReadableCopy(folder))
            XCTAssertEqual(try Data(contentsOf: original), bytes)
        }
        try check(open())
        XCTAssertFalse(ClipboardArchive.hasReadableCopy(folder))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    func testConflictingPlaintextIsNamedAndBothDatabasesSurvive() throws {
        try seeded().convert(using: key)
        try open().close()
        let bytes = try Data(contentsOf: database)
        let conflict = folder.appendingPathComponent("history.sqlite")
        try image.write(to: conflict)
        XCTAssertThrowsError(try open()) { error in
            XCTAssertTrue(error.localizedDescription.contains("history.sqlite "))
            XCTAssertTrue(error.localizedDescription.contains("history.sqlite.enc"))
        }
        XCTAssertTrue(ClipboardArchive.hasReadableCopy(folder))
        XCTAssertEqual(try Data(contentsOf: conflict), image)
        XCTAssertEqual(try Data(contentsOf: database), bytes)
    }

    func testUnrecoverableNewKeyNeverStartsConversion() throws {
        struct DifferentKey: ClipboardKeyProvider {
            func key(createIfMissing: Bool) throws -> SymmetricKey { SymmetricKey(size: .bits256) }
        }
        let store = try seeded()
        XCTAssertThrowsError(try store.convert(using: Key(value: nil)))
        XCTAssertThrowsError(try store.convert(using: DifferentKey()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        try check(store)
    }
}
