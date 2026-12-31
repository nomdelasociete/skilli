import CryptoKit
import Foundation
@testable import SkilliCore

/// Files as Raycast and Alfred write them, made here from invented data:
/// never a real export.
enum ImportFixtures {
    static let passphrase = "correct horse"
    /// A one-pixel PNG.
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!

    static func json(_ value: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: value)
    }

    static func deflated(_ data: Data) -> Data {
        // Apple's "zlib" is deflate's raw stream.
        try! (data as NSData).compressed(using: .zlib) as Data
    }

    static func little(_ value: Int, _ bytes: Int) -> Data {
        Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }

    static func gzipped(_ data: Data) -> Data {
        Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3]) + deflated(data) + little(Int(ImportUnpack.crc32(data)), 4) + little(data.count, 4)
    }

    private static let salt = Data((0..<16).map { UInt8($0 * 7) })
    /// Derived once: scrypt is slow on purpose, and slower in a debug build.
    private static let key = ImportScrypt.key(passphrase: Data(passphrase.utf8), salt: salt, n: 16_384, r: 8, p: 1, length: 32)
        .read { SymmetricKey(data: $0) }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Raycast 2's container, encrypted or not.
    static func container(_ payload: Data, encrypted: Bool = false, version: Int = 3, plainHeader: Bool = false) -> Data {
        var header: [String: Any] = ["schemaVersion": version, "appVersion": "2.0.0"]
        var body = gzipped(payload)
        if encrypted {
            let iv = Data((0..<16).map { UInt8($0 + 40) })
            let box = try! AES.GCM.seal(body, using: key, nonce: .init(data: iv))
            body = box.ciphertext + box.tag
            header["encryption"] = ["iv": hex(iv), "salt": hex(salt)]
        }
        let head = plainHeader ? json(header) : gzipped(json(header))
        return Data("RAYCFG3\n".utf8) + little(head.count, 4) + head + body
    }

    /// Raycast 2's first exports: JSON around the payload in hex.
    static func envelope(_ payload: Data, version: Int, encrypted: Bool = false) -> Data {
        var root: [String: Any] = ["schemaVersion": version]
        var body = version == 1 ? payload : gzipped(payload)
        if encrypted {
            let iv = Data((0..<12).map { UInt8($0 + 90) })
            let box = try! AES.GCM.seal(body, using: key, nonce: .init(data: iv))
            body = box.ciphertext
            root["encryption"] = ["iv": hex(iv), "salt": hex(salt), "authTag": hex(box.tag)]
        }
        root["data"] = hex(body)
        return json(root)
    }

    struct ZipFile {
        var name: String
        var data: Data
        var stored = false
        /// What the archive says it unpacks to, when it lies.
        var saysSize: Int?
        var flags = 0
        /// Unix's mode, in the directory.
        var mode = 0
        /// What the file's own header says, when it is not what the
        /// directory does.
        var localName: String?
        var localFlags: Int?
        var localCRC: Int?
        var localPacked: Int?
        var localSize: Int?
    }

    static func zip(_ files: [ZipFile]) -> Data {
        var body = Data()
        var directory = Data()
        for file in files {
            let packed = file.stored ? file.data : deflated(file.data)
            let method = little(file.stored ? 0 : 8, 2) + little(0, 4)
            let crc = Int(ImportUnpack.crc32(file.data))
            let size = file.saysSize ?? file.data.count
            let localName = file.localName ?? file.name
            var listed = Data("PK\u{1}\u{2}".utf8) + little(0x0314, 2) + little(20, 2) + little(file.flags, 2) + method
            listed += little(crc, 4) + little(packed.count, 4) + little(size, 4)
            listed += little(file.name.utf8.count, 2) + little(0, 10) + little(file.mode, 2) + little(body.count, 4)
            directory += listed + Data(file.name.utf8)
            var own = Data("PK\u{3}\u{4}".utf8) + little(20, 2) + little(file.localFlags ?? file.flags, 2) + method
            own += little(file.localCRC ?? crc, 4) + little(file.localPacked ?? packed.count, 4) + little(file.localSize ?? size, 4)
            own += little(localName.utf8.count, 2) + little(0, 2)
            body += own + Data(localName.utf8) + packed
        }
        return body + directory + Data("PK\u{5}\u{6}".utf8) + little(0, 4) + little(files.count, 2) + little(files.count, 2)
            + little(directory.count, 4) + little(body.count, 4) + little(0, 2)
    }

    static func alfred(_ snippets: [[String: Any]], prefix: String = "", suffix: String = "") -> Data {
        let info = try! PropertyListSerialization.data(fromPropertyList: ["snippetkeywordprefix": prefix, "snippetkeywordsuffix": suffix],
                                                       format: .xml, options: 0)
        return zip([ZipFile(name: "info.plist", data: info)] + snippets.enumerated().map { index, snippet in
            ZipFile(name: "Snippet \(index).json", data: json(["alfredsnippet": snippet]))
        })
    }

    /// One copy as Raycast keeps it.
    static func copy(_ title: String, _ kept: [[String: String]], pinned: Bool = false, at: String = "2026-10-07T12:00:00.250Z") -> [String: Any] {
        ["title": title, "items": [["representations": kept]], "pinned": pinned, "createdAt": at, "source": ["name": "Notes"]]
    }

    static func words(_ text: String) -> [String: String] {
        ["content": text, "contentType": "text", "mimeType": "text/plain;charset=utf-8"]
    }

    static let export: Data = json([
        "snippets": ["schemaVersion": 1, "snippets": [["title": "Signature", "text": "Best,\nMargot Martin", "keyword": ";sig"],
                                                      ["title": "Order", "text": "Order {uuid}"]]],
        "quicklinks": ["schemaVersion": 1, "quicklinks": [["name": "Docs", "link": "https://example.com/search?q={Query}"],
                                                          ["name": "Notes", "link": "file:///Users/me/notes"]]],
        "clipboardHistory": ["schemaVersion": 1, "clipboardEntries": [copy("Bonjour Camille", [words("Bonjour Camille")], pinned: true)]]
    ])
}
