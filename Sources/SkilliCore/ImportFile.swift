import Foundation

/// Why a migration file could not be read, and what to do about it
/// (rule 6): each in one or two sentences the sheet shows as they are.
public enum ImportFailure: Error, Equatable, LocalizedError {
    /// Encrypted: its passphrase is asked for.
    case passphraseNeeded
    case wrongPassphrase
    /// Raycast 1.x's own encryption.
    case oldEncryption
    /// Past `ImportFile.largest`, or unpacked past `largestUnpacked`.
    case tooLarge
    case tooMany
    case damaged
    /// A Raycast format newer than the ones read here.
    case newerRaycast
    case unknown
    case nothing

    public var errorDescription: String? {
        switch self {
        case .passphraseNeeded: "This file is encrypted: type the passphrase it was exported with."
        case .wrongPassphrase: "That passphrase does not open this file. It is the one set in Raycast when it was exported."
        case .oldEncryption:
            "skil.li can't open files encrypted by Raycast 1.x. In Raycast, run Export Snippets and Export Quicklinks, then import those files."
        case .tooLarge:
            "This file is too large (8 MB at most, 16 MB unpacked). In Raycast, export again without Clipboard History, or use Export Snippets and Export Quicklinks."
        case .tooMany: "This file holds more than \(ImportFile.mostEntries.formatted(.number.locale(Locale(identifier: "en_US")))) entries: export fewer at once."
        case .damaged: "This file is damaged or incomplete: export it again."
        case .newerRaycast: "This file comes from a newer Raycast than skil.li knows. Use Raycast's Export Snippets and Export Quicklinks instead."
        case .unknown:
            "skil.li does not know this file. It reads Raycast's .rayconfig and JSON exports, Alfred's .alfredsnippets, macOS's text replacements (.plist), Espanso's .yml and CSV tables."
        case .nothing: "There is no snippet, quicklink or copy in this file."
        }
    }
}

/// What a file holds, as the app that made it wrote it: nothing decided
/// yet (`ImportPlan` does, against what the user has).
public struct ImportContents: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case raycast, alfred, textReplacements, espanso, table

        /// "Imported from Alfred".
        public var title: String {
            switch self {
            case .raycast: "Raycast"
            case .alfred: "Alfred"
            case .textReplacements: "macOS Text Replacements"
            case .espanso: "Espanso"
            case .table: "a Table"
            }
        }
    }

    public struct SnippetItem: Equatable, Sendable {
        public var name: String
        /// As written there, spaces included.
        public var keyword: String
        public var text: String
        /// False: the other app did not expand it as it was typed
        /// (Alfred's `dontautoexpand`).
        public var expands = true
    }

    public struct LinkItem: Equatable, Sendable {
        public var name: String
        public var link: String
    }

    public struct CopyItem: Equatable, Sendable {
        public enum Content: Equatable, Sendable {
            case text(String)
            /// A PNG the other app keeps on this Mac.
            case pictureFile(String)
            /// A PNG inside the file.
            case picture(Data)
            /// A picture that is not a PNG.
            case otherPicture
            /// Files copied in Finder.
            case files
            case nothing
        }

        public var title: String
        public var content: Content
        public var appName: String?
        public var copiedAt: Date?
        public var pinned = false
        /// The words the other app read in the picture.
        public var ocr: String?
    }

    public var source: Source
    public var snippets: [SnippetItem] = []
    public var links: [LinkItem] = []
    public var copies: [CopyItem] = []
    /// What the reader itself could not take, by name.
    public var skipped: [ImportPlan.Skipped] = []

    var count: Int { snippets.count + links.count + copies.count + skipped.count }
}

/// A file made by Raycast, Alfred, macOS or Espanso, told by its bytes
/// (its name only for plain text) and read in memory: no tool is run,
/// nothing is unpacked on disk, nothing leaves the Mac. docs/import.md
/// has the formats.
public enum ImportFile {
    /// The largest file read, and the most it may unpack to.
    public static let largest = 8 * 1024 * 1024
    public static let largestUnpacked = 16 * 1024 * 1024
    public static let mostEntries = 10_000
    /// What the open panel offers.
    public static let extensions = ["rayconfig", "json", "alfredsnippets", "plist", "yml", "yaml", "csv", "tsv"]

    /// Reads `data`, the file called `name`. An encrypted one throws
    /// `passphraseNeeded` until `passphrase` is given.
    public static func read(_ data: Data, name: String, passphrase: String? = nil) throws -> ImportContents {
        guard data.count <= largest else { throw ImportFailure.tooLarge }
        guard !data.isEmpty else { throw ImportFailure.nothing }
        let contents = try contents(of: data, type: (name as NSString).pathExtension.lowercased(), passphrase: passphrase)
        guard contents.count <= mostEntries else { throw ImportFailure.tooMany }
        guard contents.count > 0 else { throw ImportFailure.nothing }
        return contents
    }

    private static func contents(of data: Data, type: String, passphrase: String?) throws -> ImportContents {
        if RaycastArchive.isArchive(data) {
            return try RaycastExport.contents(json: RaycastArchive.json(data, passphrase: passphrase))
        }
        if ImportZip.isZip(data) { return try AlfredCollection.contents(data) }
        if isPlist(data) { return try textReplacements(data) }
        guard let text = text(data) else {
            // Raycast 1.x's encryption has no header of its own: an IV,
            // then AES-CBC's blocks.
            if RaycastArchive.isOldEncryption(data, named: type) { throw ImportFailure.oldEncryption }
            throw ["rayconfig", "json"].contains(type) ? ImportFailure.damaged : ImportFailure.unknown
        }
        switch text.first(where: { !$0.isWhitespace }) {
        case "{", "[":
            let json = Data(text.utf8)
            return try RaycastExport.contents(json: RaycastArchive.unwrapped(json, passphrase: passphrase))
        case nil: throw ImportFailure.nothing
        default: break
        }
        if EspansoMatches.isOne(text) { return try EspansoMatches.contents(text) }
        if let contents = try SnippetTable.contents(text, type: type) { return contents }
        throw ["yml", "yaml", "rayconfig", "json"].contains(type) ? ImportFailure.damaged : ImportFailure.unknown
    }

    /// UTF-8 without its byte order mark; nil when it is not text (a NUL
    /// in it says so too).
    static func text(_ data: Data) -> String? {
        guard !data.contains(0), var text = String(data: data, encoding: .utf8) else { return nil }
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        return text
    }

    /// JSON with no NUL byte in it: nothing that writes JSON puts one.
    static func json(_ data: Data) throws -> Any {
        guard !data.contains(0), let root = try? JSONSerialization.jsonObject(with: data) else { throw ImportFailure.damaged }
        return root
    }

    // MARK: - macOS's text replacements

    private static func isPlist(_ data: Data) -> Bool {
        if data.starts(with: Data("bplist".utf8)) { return true }
        let head = String(decoding: data.prefix(512), as: UTF8.self)
        return head.contains("<plist") || head.contains("<!DOCTYPE plist")
    }

    /// The file System Settings → Keyboard → Text Replacements makes when
    /// its rows are dragged out: `[{shortcut, phrase}]`.
    private static func textReplacements(_ data: Data) throws -> ImportContents {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) else { throw ImportFailure.damaged }
        if let list = root as? [Any] { try ImportBudget.check(list.count) }
        guard let rows = root as? [[String: Any]], rows.contains(where: { $0["phrase"] is String && $0["shortcut"] is String }) else {
            throw ImportFailure.unknown
        }
        // A binary one may name the same long text on every row.
        var budget = ImportBudget()
        return ImportContents(source: .textReplacements, snippets: try rows.map { row in
            let text = row["phrase"] as? String ?? ""
            let keyword = row["shortcut"] as? String ?? ""
            try budget.add(text, keyword)
            return .init(name: ImportText.name(nil, or: text), keyword: keyword, text: text)
        })
    }
}

/// What a reader may still make of a file, counted as it reads and before
/// it makes it: a small file can say the same words thousands of times (a
/// prefix on every keyword, one text for many triggers).
struct ImportBudget {
    private(set) var entries = 0
    private(set) var bytes = 0

    /// One more entry, holding these texts.
    mutating func add(_ texts: String...) throws {
        entries += 1
        guard entries <= ImportFile.mostEntries else { throw ImportFailure.tooMany }
        for text in texts { bytes += text.utf8.count }
        guard bytes <= ImportFile.largestUnpacked else { throw ImportFailure.tooLarge }
    }

    /// A list of `count` about to be read.
    static func check(_ count: Int) throws {
        guard count <= ImportFile.mostEntries else { throw ImportFailure.tooMany }
    }
}

/// Words from another app made fit for skil.li's files.
enum ImportText {
    /// A name on one line without control characters, at most 120
    /// characters; none: the text's first 40, as `RaycastImport` does.
    static func name(_ name: String?, or text: String) -> String {
        let own = cleaned(name ?? "")
        return own.isEmpty ? cleaned(String(text.prefix(40))) : String(own.prefix(120))
    }

    private static func cleaned(_ text: String) -> String {
        let line = RaycastImport.oneLine(text)
        return String(String.UnicodeScalarView(line.unicodeScalars.filter { !isControl($0) || $0 == "\t" }))
            .trimmingCharacters(in: .whitespaces)
    }

    /// Control characters a text has no use for: new lines and tabs aside.
    /// Typed in a terminal, an escape sequence does things.
    static func hasControls(_ text: String) -> Bool {
        text.unicodeScalars.contains { isControl($0) && $0 != "\n" && $0 != "\r" && $0 != "\t" }
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control
    }

    /// Lines end with "\n", whatever the other app wrote.
    static func lines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
}
