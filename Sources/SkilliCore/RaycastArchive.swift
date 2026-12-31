import CryptoKit
import Foundation

/// Raycast's `.rayconfig` (Export Settings & Data) opened in memory, down
/// to its JSON. Three kinds (docs/import.md):
///
/// - Raycast 2: `RAYCFG3\n`, the header's length (4 bytes, little-endian),
///   the header (gzip or plain JSON), then the payload, gzipped, encrypted
///   when the header says how, its 16-byte tag last.
/// - Raycast 2's first ones: gzip or plain JSON `{schemaVersion, data,
///   encryption?}`, `data` in hex, gzipped from version 2 on.
/// - Raycast 1: gzip JSON. Its encrypted ones are not read
///   (`ImportFailure.oldEncryption`).
///
/// Encrypted ones are AES-256-GCM, their key derived from the passphrase
/// with scrypt.
enum RaycastArchive {
    private static let magic = Data("RAYCFG3\n".utf8)
    /// Any version of the container.
    private static let family = Data("RAYCFG".utf8)
    /// OpenSSL's own header.
    private static let salted = Data("Salted__".utf8)
    private static let largestHeader = 1024 * 1024
    private static let tagLength = 16

    /// Told by its first bytes: the container, or gzip.
    static func isArchive(_ data: Data) -> Bool {
        data.starts(with: family) || ImportUnpack.isGzip(data) || data.starts(with: salted)
    }

    /// Raycast 1.x encrypted: AES-CBC, with nothing that says so. A
    /// `.rayconfig` of whole 16-byte blocks that is none of the others.
    static func isOldEncryption(_ data: Data, named type: String) -> Bool {
        type == "rayconfig" && data.count >= 32 && data.count % 16 == 0 && data.first != UInt8(ascii: "{") && data.first != UInt8(ascii: "[")
    }

    static func json(_ data: Data, passphrase: String?) throws -> Data {
        if data.starts(with: salted) { throw ImportFailure.oldEncryption }
        guard data.starts(with: family) else {
            return try unwrapped(ImportUnpack.gunzip(data, limit: ImportFile.largestUnpacked), passphrase: passphrase)
        }
        guard data.starts(with: magic) else { throw ImportFailure.newerRaycast }
        let start = magic.count + 4
        guard data.count > start else { throw ImportFailure.damaged }
        let length = Int(ImportUnpack.uint32(data, at: magic.count))
        guard length > 0, length <= largestHeader, start + length < data.count else { throw ImportFailure.damaged }
        let base = data.startIndex
        let packed = data.subdata(in: base + start..<base + start + length)
        let headerJSON = ImportUnpack.isGzip(packed) ? try ImportUnpack.gunzip(packed, limit: largestHeader) : packed
        guard let header = try ImportFile.json(headerJSON) as? [String: Any], let version = header["schemaVersion"] as? Int else {
            throw ImportFailure.damaged
        }
        guard version == 3 else { throw ImportFailure.newerRaycast }
        var payload = data.subdata(in: base + start + length..<data.endIndex)
        if let encryption = try encryption(header) {
            guard payload.count > tagLength else { throw ImportFailure.damaged }
            payload = try opened(payload.dropLast(tagLength), tag: payload.suffix(tagLength), encryption, passphrase: passphrase)
        }
        return ImportUnpack.isGzip(payload) ? try ImportUnpack.gunzip(payload, limit: ImportFile.largestUnpacked) : payload
    }

    /// The JSON inside `{schemaVersion, data, encryption?}`; any other
    /// JSON as it is.
    static func unwrapped(_ json: Data, passphrase: String?) throws -> Data {
        guard let root = try ImportFile.json(json) as? [String: Any], let hex = root["data"] as? String,
              let version = root["schemaVersion"] as? Int else { return json }
        guard (1...2).contains(version) else { throw ImportFailure.newerRaycast }
        guard var payload = bytes(hex: hex) else { throw ImportFailure.damaged }
        if let encryption = try encryption(root) {
            guard let tag = (encryption["authTag"] as? String).flatMap(bytes(hex:)), tag.count == tagLength else { throw ImportFailure.damaged }
            payload = try opened(payload, tag: tag, encryption, passphrase: passphrase)
        }
        return ImportUnpack.isGzip(payload) ? try ImportUnpack.gunzip(payload, limit: ImportFile.largestUnpacked) : payload
    }

    /// How it is encrypted; nil when it is not. Anything there that is not
    /// a set of parameters is damage, never "not encrypted".
    private static func encryption(_ header: [String: Any]) throws -> [String: Any]? {
        guard let value = header["encryption"], !(value is NSNull) else { return nil }
        guard let parameters = value as? [String: Any] else { throw ImportFailure.damaged }
        return parameters
    }

    /// Decrypted, once the tag proves the passphrase is right and nothing
    /// was changed. A wrong passphrase and a changed file look the same.
    private static func opened(_ sealed: Data, tag: Data, _ encryption: [String: Any], passphrase: String?) throws -> Data {
        // CryptoKit takes 12 bytes or more: Raycast writes 16 (12 in its
        // first exports), which GCM hashes into its counter.
        guard let salt = (encryption["salt"] as? String).flatMap(bytes(hex:)), (8...64).contains(salt.count),
              let iv = (encryption["iv"] as? String).flatMap(bytes(hex:)), [12, 16].contains(iv.count) else { throw ImportFailure.damaged }
        guard let passphrase, !passphrase.isEmpty else { throw ImportFailure.passphraseNeeded }
        var words = Data(passphrase.utf8)
        defer { words.resetBytes(in: words.startIndex..<words.endIndex) }
        let secret = ImportScrypt.key(passphrase: words, salt: salt, n: 16_384, r: 8, p: 1, length: 32)
        // A `SymmetricKey` zeroes its own copy; `secret` zeroes this one.
        let key = secret.read { SymmetricKey(data: $0) }
        do {
            return try AES.GCM.open(.init(nonce: .init(data: iv), ciphertext: sealed, tag: tag), using: key)
        } catch {
            throw ImportFailure.wrongPassphrase
        }
    }

    static func bytes(hex: String) -> Data? {
        var output = Data(capacity: hex.utf8.count / 2)
        var high: UInt8?
        for character in Data(hex.utf8) {
            let digit: UInt8
            switch character {
            case 0x30...0x39: digit = character - 0x30
            case 0x41...0x46: digit = character - 0x41 + 10
            case 0x61...0x66: digit = character - 0x61 + 10
            default: return nil
            }
            if let first = high {
                output.append(first << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return high == nil ? output : nil
    }
}

/// What Raycast's JSON holds: a whole export by category (Raycast 2's
/// `snippets`, `quicklinks`, `clipboardHistory`, Raycast 1's
/// `builtin_package_…`), or the lists Export Snippets and Export
/// Quicklinks save.
enum RaycastExport {
    static func contents(json: Data) throws -> ImportContents {
        let root = try ImportFile.json(json)
        var contents = ImportContents(source: .raycast)
        if let list = root as? [[String: Any]] {
            try ImportBudget.check(list.count)
            contents.snippets = snippets(list)
            contents.links = links(list)
        } else if let root = root as? [String: Any] {
            // One of Alfred's own files, out of its archive.
            if let snippet = AlfredCollection.snippet(root) { return ImportContents(source: .alfred, snippets: [snippet]) }
            let kept = (snippets: list(root, "snippets"), links: list(root, "quicklinks"),
                        copies: (root["clipboardHistory"] as? [String: Any])?["clipboardEntries"] as? [[String: Any]] ?? [])
            // All of them together, before any is read.
            try ImportBudget.check(kept.snippets.count + kept.links.count + kept.copies.count)
            contents.snippets = snippets(kept.snippets)
            contents.links = links(kept.links)
            contents.copies = kept.copies.map(copy)
        }
        return contents
    }

    /// `{"snippets": [...]}`, `{"snippets": {"snippets": [...]}}`, and
    /// Raycast 1's `{"builtin_package_snippets": {"snippets": [...]}}`.
    private static func list(_ root: [String: Any], _ name: String) -> [[String: Any]] {
        for category in [root[name], root["builtin_package_\(name)"]] {
            if let list = category as? [[String: Any]] { return list }
            if let list = (category as? [String: Any])?[name] as? [[String: Any]] { return list }
        }
        return []
    }

    private static func string(_ item: [String: Any], _ keys: String...) -> String? {
        keys.lazy.compactMap { item[$0] as? String }.first { !$0.isEmpty }
    }

    private static func snippets(_ list: [[String: Any]]) -> [ImportContents.SnippetItem] {
        list.compactMap { item in
            guard item["link"] == nil, item["url"] == nil, item["text"] != nil || item["content"] != nil else { return nil }
            let text = string(item, "text", "content") ?? ""
            return .init(name: ImportText.name(string(item, "name", "title"), or: text), keyword: string(item, "keyword", "alias") ?? "", text: text)
        }
    }

    private static func links(_ list: [[String: Any]]) -> [ImportContents.LinkItem] {
        list.compactMap { item in
            guard let link = string(item, "link", "url") else { return nil }
            return .init(name: ImportText.name(string(item, "name", "title"), or: link), link: link)
        }
    }

    // MARK: - Clipboard history

    /// One copy, by the formats Raycast kept of it: its plain text, else
    /// its picture, else what it says it is.
    private static func copy(_ entry: [String: Any]) -> ImportContents.CopyItem {
        let kept = (entry["items"] as? [[String: Any]] ?? []).flatMap { $0["representations"] as? [[String: Any]] ?? [] }.compactMap { item in
            (item["content"] as? String).map { (type: (item["mimeType"] as? String ?? "").lowercased(), form: item["contentType"] as? String ?? "", content: $0) }
        }
        func text(_ type: String) -> String? {
            kept.first { $0.form != "url" && $0.form != "blob" && $0.type.hasPrefix(type) && !$0.content.isEmpty }?.content
        }
        let addresses = text("text/uri-list")
        let picture = kept.first { $0.type == "image/png" }
        let isFiles = addresses?.hasPrefix("file://") == true || kept.contains { $0.form == "url" && !$0.type.hasPrefix("image/") }
        let content: ImportContents.CopyItem.Content = if isFiles, picture == nil {
            .files
        } else if let words = text("text/plain") ?? (isFiles ? nil : addresses) {
            .text(words)
        } else if let picture {
            if picture.form == "url" {
                path(picture.content).map { .pictureFile($0) } ?? .nothing
            } else {
                Data(base64Encoded: picture.content).map { .picture($0) } ?? .nothing
            }
        } else if kept.contains(where: { $0.type.hasPrefix("image/") }) {
            .otherPicture
        } else {
            .nothing
        }
        let source = (entry["source"] as? [String: Any])?["name"] as? String
        return .init(title: ImportText.name(entry["title"] as? String, or: ""), content: content,
                     appName: source.map { ImportText.name($0, or: "") }.flatMap { $0.isEmpty ? nil : $0 },
                     copiedAt: date(entry["createdAt"]) ?? date(entry["updatedAt"]),
                     pinned: (entry["pinned"] as? NSNumber)?.boolValue ?? false,
                     ocr: text("application/vnd.raycast.ocr"))
    }

    /// An absolute path, written as one or as a file:// address.
    private static func path(_ content: String) -> String? {
        let path = content.hasPrefix("file://") ? URL(string: content)?.path(percentEncoded: false) : content
        return path?.hasPrefix("/") == true ? path : nil
    }

    /// "2026-10-07T12:00:00.000Z", or seconds or milliseconds since 1970.
    private static func date(_ value: Any?) -> Date? {
        if let text = value as? String {
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text))
        }
        guard let number = (value as? NSNumber)?.doubleValue, number.isFinite, number > 0 else { return nil }
        return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1_000 : number)
    }
}
