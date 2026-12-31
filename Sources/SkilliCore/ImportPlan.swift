import CryptoKit
import Foundation

/// What importing a file would do, decided before anything is written:
/// what is ready, what is left out and why, what to know about the rest.
/// The same file and the same skil.li give the same plan. Nothing the user
/// has is ever changed or replaced (docs/import.md).
public struct ImportPlan: Equatable, Sendable {
    public enum Kind: Int, CaseIterable, Sendable {
        case snippet, quicklink, copy

        /// "1 snippet", "40 copies".
        public func counted(_ count: Int) -> String {
            let noun = switch self {
            case .snippet: count == 1 ? "snippet" : "snippets"
            case .quicklink: count == 1 ? "quicklink" : "quicklinks"
            case .copy: count == 1 ? "copy" : "copies"
            }
            return "\(count) \(noun)"
        }
    }

    /// Why something stays out.
    public enum Reason: Hashable, Sendable {
        case alreadyHere, empty, unreadable, controlCharacters
        case keywordTaken, keywordHasSpaces, keywordTooShort, keywordTooLong
        /// "Espanso's “vars”": what skil.li has no equal for.
        case needs(String)
        case notWeb, badAddress
        case placeholders([String])
        case copiedFiles, pictureMissing, pictureNotPNG, pictureElsewhere, tooLarge, secret, tooOld, historyOff

        /// After the name: "Signature: its keyword is already used by
        /// another snippet".
        public var line: String {
            switch self {
            case .alreadyHere: "already in skil.li"
            case .empty: "nothing in it"
            case .unreadable: "could not be read"
            case .controlCharacters: "holds control characters"
            case .keywordTaken: "its keyword is already used by another snippet"
            case .keywordHasSpaces: "its keyword has a space in it"
            case .keywordTooShort: "its keyword is a single character: skil.li needs two"
            case .keywordTooLong: "its keyword is over \(ImportPlan.longestKeyword) characters"
            case .needs(let what): "needs \(what)"
            case .notWeb: "not a web address (https:// or http://)"
            case .badAddress: "its address is not valid"
            case .placeholders(let tokens): "uses \(tokens.joined(separator: ", ")), which a quicklink here does not fill"
            case .copiedFiles: "copied files, not their text"
            case .pictureMissing: "its picture is no longer on this Mac"
            case .pictureNotPNG: "its picture is not a PNG"
            case .pictureElsewhere: "its picture is outside Raycast's own folder"
            case .tooLarge: "too large for the history"
            case .secret: "looks like a key or a token, which Settings → Clipboard never keeps"
            case .tooOld: "older than Settings → Clipboard keeps copies"
            case .historyOff: "the clipboard history is off in Settings → Clipboard"
            }
        }
    }

    public struct Skipped: Equatable, Sendable {
        public let kind: Kind
        public let name: String
        public let reason: Reason

        public init(kind: Kind, name: String, reason: Reason) {
            self.kind = kind
            self.name = name
            self.reason = reason
        }
    }

    /// Something imported, with a difference to know.
    public enum Note: Equatable, Sendable {
        /// Typed as written: skil.li does not fill them.
        case placeholders(name: String, tokens: [String])
        /// The other app did not expand it as it was typed: it comes
        /// without its keyword, or skil.li would.
        case keywordLeftOff(name: String, keyword: String)
        /// Another snippet has the name: both stay.
        case sameName(String)

        public var line: String {
            switch self {
            case .placeholders(let name, let tokens): "“\(name)”: \(tokens.joined(separator: ", ")) stays as written."
            case .keywordLeftOff(let name, let keyword): "“\(name)”: without its keyword \(keyword), which did not expand by itself."
            case .sameName(let name): "“\(name)”: the name of another snippet too, both stay."
            }
        }
    }

    /// A copy ready for the clipboard history.
    public struct Copy: Equatable, Sendable {
        public enum Content: Equatable, Sendable {
            case text(String)
            /// A PNG file on this Mac, read again as it is imported.
            case pictureFile(String, size: String)
            case picture(Data, size: String)
        }

        public let content: Content
        /// Its identity in the history (`hash`).
        public let hash: String
        public let appName: String?
        public let copiedAt: Date
        public let pinned: Bool
        public let ocr: String?
    }

    /// What the user has now, and what the history keeps.
    public struct Existing: Sendable {
        public var snippets: [Snippet]
        public var quicklinks: [Quicklink]
        /// The history's copies, by `hash`.
        public var copies: Set<String>
        public var keepsHistory: Bool
        /// Copies made before go within the hour, but for the pinned ones.
        public var historyStarts: Date?
        /// Keys and tokens are kept too.
        public var keepsSecrets: Bool

        public init(snippets: [Snippet] = [], quicklinks: [Quicklink] = [], copies: Set<String> = [], keepsHistory: Bool = true,
                    historyStarts: Date? = nil, keepsSecrets: Bool = false) {
            self.snippets = snippets
            self.quicklinks = quicklinks
            self.copies = copies
            self.keepsHistory = keepsHistory
            self.historyStarts = historyStarts
            self.keepsSecrets = keepsSecrets
        }
    }

    /// A picture's file, as the app found it.
    public enum PictureFile: Sendable {
        case data(Data)
        case missing
        /// Not in Raycast's own folder, reached through a link, or not a
        /// plain file.
        case elsewhere
        case unreadable
        case tooLarge
    }

    /// The matcher holds the last 48 characters typed, the space that may
    /// end a keyword among them.
    public static let longestKeyword = 40

    public let source: ImportContents.Source
    public private(set) var snippets: [Snippet] = []
    public private(set) var quicklinks: [Quicklink] = []
    public private(set) var copies: [Copy] = []
    public private(set) var skipped: [Skipped]
    public private(set) var notes: [Note] = []

    public init(_ contents: ImportContents, into existing: Existing, now: Date = .now, picture: (String) -> PictureFile = { _ in .missing }) {
        source = contents.source
        skipped = contents.skipped
        addSnippets(contents.snippets, existing.snippets)
        addQuicklinks(contents.links, existing.quicklinks)
        addCopies(contents.copies, existing, now: now, picture: picture)
    }

    public var isEmpty: Bool { snippets.isEmpty && quicklinks.isEmpty && copies.isEmpty }

    /// "12 snippets, 3 quicklinks and 40 copies"; "nothing".
    public var summary: String {
        Self.summary(snippets: snippets.count, quicklinks: quicklinks.count, copies: copies.count)
    }

    public static func summary(snippets: Int, quicklinks: Int, copies: Int) -> String {
        let parts = [(Kind.snippet, snippets), (.quicklink, quicklinks), (.copy, copies)].filter { $0.1 > 0 }.map { $0.0.counted($0.1) }
        guard let last = parts.last else { return "nothing" }
        return parts.count == 1 ? last : parts.dropLast().joined(separator: ", ") + " and " + last
    }

    /// What is left out, told once per reason, the kinds in order, the
    /// most frequent reason first.
    public struct Group: Equatable, Sendable {
        public let kind: Kind
        public let reason: Reason
        /// In the file's order. A copy's is its first words.
        public let names: [String]
    }

    public var groups: [Group] {
        Kind.allCases.flatMap { kind -> [Group] in
            var names: [Reason: [String]] = [:]
            var order: [Reason] = []
            for item in skipped where item.kind == kind {
                if names[item.reason] == nil { order.append(item.reason) }
                names[item.reason, default: []].append(item.name)
            }
            let groups = order.map { Group(kind: kind, reason: $0, names: names[$0] ?? []) }
            return groups.enumerated().sorted { ($1.element.names.count, $0.offset) < ($0.element.names.count, $1.offset) }.map(\.element)
        }
    }

    /// The clipboard history's identity of a copy: same content, same hash.
    public static func hash(_ kind: String, _ data: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(kind.utf8))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// "1280×720", from the PNG's own header; nil when it is not a PNG.
    public static func pngSize(_ data: Data) -> String? {
        let head = [UInt8](data.prefix(24))
        guard head.count == 24, head.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), head[12..<16].elementsEqual("IHDR".utf8) else {
            return nil
        }
        func number(_ at: Int) -> Int { head[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        guard number(16) > 0, number(20) > 0 else { return nil }
        return "\(number(16))×\(number(20))"
    }

    // MARK: - Deciding

    private mutating func addSnippets(_ items: [ImportContents.SnippetItem], _ existing: [Snippet]) {
        var keywords = Set(existing.map(\.keyword).filter { !$0.isEmpty })
        // Told apart by what they type: the same text under another name
        // is the user's choice, under the same one it is the same snippet,
        // but for another keyword of its own (Espanso's several triggers).
        var known = Set(existing.map { [$0.name, $0.text] })
        var names = Set(existing.map(\.name))
        var texts: [String: String] = [:]
        for snippet in existing where !snippet.keyword.isEmpty { texts[snippet.keyword] = snippet.text }
        for item in items {
            let text = ImportText.lines(item.text)
            let keyword = item.expands ? item.keyword : ""
            func skip(_ reason: Reason) { skipped.append(Skipped(kind: .snippet, name: item.name, reason: reason)) }
            if text.isEmpty { skip(.empty); continue }
            if ImportText.hasControls(text) || ImportText.hasControls(keyword) { skip(.controlCharacters); continue }
            let isKnown = known.contains([item.name, text])
            if keyword.isEmpty ? isKnown : texts[keyword] == text { skip(.alreadyHere); continue }
            if keyword.contains(where: \.isWhitespace) { skip(.keywordHasSpaces); continue }
            if keyword.count == 1 { skip(.keywordTooShort); continue }
            if keyword.count > Self.longestKeyword { skip(.keywordTooLong); continue }
            if !keyword.isEmpty {
                guard keywords.insert(keyword).inserted else { skip(.keywordTaken); continue }
                texts[keyword] = text
            }
            known.insert([item.name, text])
            snippets.append(Snippet(id: "", name: item.name, keyword: keyword, text: text))
            if !names.insert(item.name).inserted, !isKnown { notes.append(.sameName(item.name)) }
            if !item.expands, !item.keyword.isEmpty { notes.append(.keywordLeftOff(name: item.name, keyword: item.keyword)) }
            let unknown = Self.once(RaycastImport.placeholders(in: text).filter { !RaycastImport.snippetPlaceholders.contains($0) })
            if !unknown.isEmpty, !isKnown { notes.append(.placeholders(name: item.name, tokens: unknown)) }
        }
    }

    private mutating func addQuicklinks(_ items: [ImportContents.LinkItem], _ existing: [Quicklink]) {
        var known = Set(existing.map(\.url))
        for item in items {
            func skip(_ reason: Reason) { skipped.append(Skipped(kind: .quicklink, name: item.name, reason: reason)) }
            let link = item.link.trimmingCharacters(in: .whitespacesAndNewlines)
            guard link.hasPrefix("https://") || link.hasPrefix("http://") else { skip(.notWeb); continue }
            guard let url = RaycastImport.quicklinkURL(link) else {
                skip(.placeholders(Self.once(RaycastImport.placeholders(in: link))))
                continue
            }
            let quicklink = Quicklink(name: item.name, keyword: "", url: url)
            guard !ImportText.hasControls(url), !url.contains(where: \.isNewline), quicklink.address(for: "test")?.host()?.isEmpty == false else {
                skip(.badAddress)
                continue
            }
            guard known.insert(url).inserted else { skip(.alreadyHere); continue }
            quicklinks.append(quicklink)
        }
    }

    private mutating func addCopies(_ items: [ImportContents.CopyItem], _ existing: Existing, now: Date, picture: (String) -> PictureFile) {
        var known = existing.copies
        for item in items {
            func skip(_ reason: Reason) { skipped.append(Skipped(kind: .copy, name: item.title, reason: reason)) }
            // One read again tomorrow is no newer than today.
            let copiedAt = min(item.copiedAt ?? now, now)
            guard existing.keepsHistory else { skip(.historyOff); continue }
            if !item.pinned, let starts = existing.historyStarts, copiedAt < starts { skip(.tooOld); continue }
            let content: Copy.Content
            let hash: String
            switch item.content {
            case .files: skip(.copiedFiles); continue
            case .nothing: skip(.empty); continue
            case .otherPicture: skip(.pictureNotPNG); continue
            case .text(let text):
                guard text.contains(where: { !$0.isWhitespace }) else { skip(.empty); continue }
                // SQLite would end the text there.
                guard !text.unicodeScalars.contains("\0") else { skip(.controlCharacters); continue }
                guard text.utf8.count <= ClipboardPolicy.textLimit else { skip(.tooLarge); continue }
                guard existing.keepsSecrets || (ClipboardSecret.name(of: text) == nil && ClipboardSecret.held(in: text) == nil) else {
                    skip(.secret)
                    continue
                }
                content = .text(text)
                hash = Self.hash("text", Data(text.utf8))
            case .picture(let data):
                guard let size = Self.pngSize(data) else { skip(.pictureNotPNG); continue }
                content = .picture(data, size: size)
                hash = Self.hash("image", data)
            case .pictureFile(let path):
                switch picture(path) {
                case .missing: skip(.pictureMissing); continue
                case .elsewhere: skip(.pictureElsewhere); continue
                case .unreadable: skip(.unreadable); continue
                case .tooLarge: skip(.tooLarge); continue
                case .data(let data):
                    guard let size = Self.pngSize(data) else { skip(.pictureNotPNG); continue }
                    content = .pictureFile(path, size: size)
                    hash = Self.hash("image", data)
                }
            }
            guard known.insert(hash).inserted else { skip(.alreadyHere); continue }
            let ocr = item.ocr.flatMap { $0.unicodeScalars.contains("\0") || $0.utf8.count > ClipboardPolicy.textLimit ? nil : $0 }
            copies.append(Copy(content: content, hash: hash, appName: item.appName, copiedAt: copiedAt, pinned: item.pinned, ocr: ocr))
        }
    }

    private static func once(_ tokens: [String]) -> [String] {
        tokens.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}
