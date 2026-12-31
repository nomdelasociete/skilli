@testable import SkilliCore
import XCTest

final class ImportPictureTests: XCTestCase {
    private var home = URL(fileURLWithPath: "/")
    private var folder: URL { home.appendingPathComponent("Library/Application Support/com.raycast.macos") }

    override func setUpWithError() throws {
        // Without a link in it: /var is one on a Mac.
        let real = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(real) }
        home = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("skilli-pictures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Clipboard"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func read(_ path: String, limit: Int = 1_000) -> String {
        switch ImportPicture.read(path, home: home.path, limit: limit) {
        case .data(let data): "data \(data.count)"
        case .missing: "missing"
        case .elsewhere: "elsewhere"
        case .unreadable: "unreadable"
        case .tooLarge: "too large"
        }
    }

    func testOnlyRaycastsOwnFolder() {
        let home = "/Users/me"
        let good = "/Users/me/Library/Application Support/com.raycast.macos/Clipboard/a.png"
        XCTAssertTrue(ImportPicture.isAllowed(good, home: home))
        XCTAssertTrue(ImportPicture.isAllowed(good, home: home + "/"))
        // "/Users/m" is not the start of "/Users/me" as a folder.
        XCTAssertFalse(ImportPicture.isAllowed(good, home: "/Users/m"))
        for path in ["/Users/me/Library/Application Support/com.raycast.macos", "/Users/me/Library/Application Support/com.raycast.macos.evil/a.png",
                     "/Users/me/Library/Application Support/com.raycast.macos/../a.png", "/Users/me/Library/Application Support/com.raycast.macos//a.png",
                     "/Users/me/Library/Application Support/com.raycast.macos/./a.png", "/Users/me/Library/Application Support/raycast/a.png",
                     "/Users/me/Library/Containers/com.raycast.macos/a.png", "/Users/me/raycast/a.png", "/Users/me/.config/raycast/a.png",
                     "/Users/me/Desktop/com.raycast.macos/a.png", "/Users/someone/Library/Application Support/com.raycast.macos/a.png",
                     "/tmp/raycast/a.png", "Library/Application Support/com.raycast.macos/a.png", "", "/Users/me"] {
            XCTAssertFalse(ImportPicture.isAllowed(path, home: home), path)
        }
    }

    func testPlainFiles() throws {
        let file = folder.appendingPathComponent("Clipboard/a.png")
        try ImportFixtures.png.write(to: file)
        XCTAssertEqual(read(file.path), "data \(ImportFixtures.png.count)")
        XCTAssertEqual(read(file.path, limit: 10), "too large")
        XCTAssertEqual(read(folder.path + "/Clipboard/gone.png"), "missing")
        XCTAssertEqual(read(folder.path + "/Clipboard"), "elsewhere", "a folder")
        XCTAssertEqual(mkfifo(folder.path + "/pipe.png", 0o600), 0)
        XCTAssertEqual(read(folder.path + "/pipe.png"), "elsewhere", "a pipe, without waiting on it")
        XCTAssertEqual(chmod(file.path, 0), 0)
        XCTAssertEqual(read(file.path), "unreadable")
    }

    /// A link as the file, as a folder on the way, or as Raycast's folder
    /// itself: refused, even one that leads back inside.
    func testNoLinkIsFollowed() throws {
        let manager = FileManager.default
        let outside = home.appendingPathComponent("Desktop")
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try ImportFixtures.png.write(to: outside.appendingPathComponent("a.png"))
        try ImportFixtures.png.write(to: folder.appendingPathComponent("Clipboard/a.png"))
        try manager.createSymbolicLink(at: folder.appendingPathComponent("file.png"), withDestinationURL: outside.appendingPathComponent("a.png"))
        try manager.createSymbolicLink(at: folder.appendingPathComponent("folder"), withDestinationURL: outside)
        try manager.createSymbolicLink(at: folder.appendingPathComponent("inside"), withDestinationURL: folder.appendingPathComponent("Clipboard"))
        for path in ["file.png", "folder/a.png", "inside/a.png"] { XCTAssertEqual(read(folder.path + "/" + path), "elsewhere", path) }
        try manager.removeItem(at: folder)
        try manager.createSymbolicLink(at: folder, withDestinationURL: outside)
        XCTAssertEqual(read(folder.path + "/a.png"), "elsewhere")
    }
}
