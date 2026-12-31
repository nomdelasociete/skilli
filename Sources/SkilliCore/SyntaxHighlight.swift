import Foundation

/// Code read into colored spans, for the clipboard history's preview and
/// the code blocks of an answer. A lexer, not a parser: it knows what a
/// string, a comment, a number or a keyword looks like, never what the
/// code means, and a language it does not know reads as most languages do.
///
/// Every place is a UTF-16 offset, as `NSAttributedString` counts, and
/// each character is read a bounded number of times whatever the text.
public enum SyntaxHighlight {
    public enum Kind: UInt8, CaseIterable, Sendable {
        case keyword, string, comment, number, type
        /// A name given a value: a JSON key, a label, `--flag`, `$VAR`.
        case key
        case punctuation
        /// Everything else. No span is made for it.
        case plain
    }

    public struct Span: Equatable, Sendable {
        public let kind: Kind
        /// UTF-16 offsets in the text.
        public let range: Range<Int>

        public init(_ kind: Kind, _ range: Range<Int>) {
            self.kind = kind
            self.range = range
        }

        public var nsRange: NSRange { NSRange(location: range.lowerBound, length: range.count) }
    }

    public enum Dialect: Equatable, Sendable { case generic, json, sql, shell }

    /// The spans of `text` in order, none over another. `language`: what
    /// the code is said to be in ("Swift", a fence's "ts"); nil or empty,
    /// told from the text.
    public static func spans(in text: String, language: String? = nil) -> [Span] {
        var lexer = Lexer(text, language: language)
        return lexer.spans(upTo: .max)
    }

    // MARK: - Lexer

    /// Reads a text piece by piece: each call goes on where the last one
    /// stopped, and a string or a comment over the cut keeps its color on
    /// both sides.
    public struct Lexer: Sendable {
        private let units: [UInt16]
        /// nil: nothing to color (prose, a language with no grammar here).
        private let grammar: Grammar?
        private var at = 0
        private var found: [Span] = []
        /// The part of the last token past the end asked for.
        private var rest: Span?
        /// The last unit read that is not a space, and whether a line
        /// started since: what tells a key from a name.
        private var before: UInt16 = 0
        private var lineStart = true
        /// Quotes that open over lines and were once found never to close:
        /// not looked for again, or a text full of them is read each time.
        private var unclosed: [UInt32] = []
        /// Up to here, code inside a string was looked for and never closed.
        private var unbalanced = 0
        /// The units read ahead to find where strings close, for the tests:
        /// it grows with the text, never faster.
        private(set) var readAhead = 0

        /// `limit`: how many UTF-16 units of `text` are read at most.
        public init(_ text: String, language: String? = nil, limit: Int = .max) {
            let whole = text as NSString
            let count = min(whole.length, max(limit, 0))
            units = [UInt16](unsafeUninitializedCapacity: count) { buffer, filled in
                if let base = buffer.baseAddress { whole.getCharacters(base, range: NSRange(location: 0, length: count)) }
                filled = count
            }
            grammar = Grammar.of(language, units: units)
        }

        /// nil when nothing is colored.
        public var dialect: Dialect? { grammar?.dialect }

        /// The spans from where the last call stopped up to `end`.
        public mutating func spans(upTo end: Int) -> [Span] {
            guard let grammar else { return [] }
            let end = min(end, units.count)
            found.removeAll(keepingCapacity: true)
            found.reserveCapacity(max(0, end - at) / 3)
            if let left = rest {
                rest = nil
                add(left.kind, left.range.lowerBound, left.range.upperBound)
            }
            while at < end { step(grammar) }
            // Only the last token can go past the end.
            if let last = found.last, last.range.upperBound > end {
                found.removeLast()
                if last.range.lowerBound < end { found.append(Span(last.kind, last.range.lowerBound..<end)) }
                rest = Span(last.kind, max(end, last.range.lowerBound)..<last.range.upperBound)
            }
            return found
        }

        // MARK: Tokens

        private func unit(_ index: Int) -> UInt16 { index >= 0 && index < units.count ? units[index] : 0 }

        private mutating func add(_ kind: Kind, _ start: Int, _ end: Int) {
            guard kind != .plain, end > start else { return }
            // Marks side by side are one span: "});".
            if kind == .punctuation, let last = found.last, last.kind == kind, last.range.upperBound == start {
                found[found.count - 1] = Span(kind, last.range.lowerBound..<end)
            } else {
                found.append(Span(kind, start..<end))
            }
        }

        /// The token from `at` to `end`, and on after it.
        private mutating func take(_ kind: Kind, to end: Int) {
            add(kind, at, end)
            before = units[end - 1]
            lineStart = false
            at = end
        }

        private mutating func step(_ grammar: Grammar) {
            let c = units[at]
            switch c {
            case .newline, .carriageReturn:
                lineStart = true
                at += 1
            case .space, .tab:
                at += 1
            case _ where c.isDigit:
                take(.number, to: numberEnd(at))
            case _ where c.isWord || (c == .dollar && grammar.dialect == .generic):
                word(grammar)
            default:
                if let end = commentEnd(grammar) {
                    add(.comment, at, end)
                    at = end
                } else if let end = quotedEnd(grammar) {
                    quoted(to: end, grammar)
                } else {
                    mark(c, grammar)
                }
            }
        }

        private mutating func word(_ grammar: Grammar) {
            let start = at
            var end = start + 1
            var word = Word()
            word.append(units[start])
            while end < units.count {
                let c = units[end]
                guard c.isWord || (c == .dollar && grammar.dialect == .generic) || (c == .dash && grammar.dashedWords && unit(end + 1).isWord) else { break }
                word.append(c)
                end += 1
            }
            // r"…", f'…', b"…", r#"…"#: the letters belong to the string.
            if end - start <= 2, units[start..<end].allSatisfy({ grammar.stringPrefixes.contains($0) }), let close = quotedEnd(grammar, from: end) {
                return quoted(to: close, grammar)
            }
            // ".default", ".type": a member, whatever its name ("0...n" is not).
            let member = before == .dot && unit(start - 1) == .dot && unit(start - 2) != .dot
            let known = member ? nil : grammar.words[grammar.ignoresCase ? word.lowercased : word]
            if grammar.dialect == .shell {
                let alone = !Self.joins(unit(start - 1)) && !Self.joins(unit(end))
                if unit(end) == .equals, start == 0 || unit(start - 1).isSpace { return take(.key, to: end) }
                return take(alone ? known ?? .plain : .plain, to: end)
            }
            // "on:" in a settings file is a name first.
            if known == .keyword, !grammar.equalsKeys { return take(.keyword, to: end) }
            if isKey(to: end, grammar) { return take(.key, to: end) }
            if let known { return take(known, to: end) }
            // "String", "T": capitals first. "MAX_SIZE" is a constant.
            let typed = grammar.capitalsAreTypes && units[start].isUpper
                && (end - start == 1 || units[start..<end].contains { $0.isLower })
            take(typed ? .type : .plain, to: end)
        }

        /// Marks inside a shell's words: "run-for-it", "/bin/test", "do.txt".
        private static func joins(_ c: UInt16) -> Bool { c == .dash || c == .dot || c == .slash || c == .equals }

        /// What ends at `end` is a name given a value: "name:" where one
        /// can start, "name =" in a settings file.
        private func isKey(to end: Int, _ grammar: Grammar, quoted: Bool = false) -> Bool {
            guard lineStart || before == .openBrace || before == .comma || before == .openParen || before == .semicolon
                    || (quoted && before == .openBracket) || (grammar.dashedWords && before == .dash) else { return false }
            var next = end
            // A space before the colon: only in JSON ("a ? b : c" elsewhere).
            if grammar.dialect == .json || grammar.equalsKeys { while unit(next).isBlank { next += 1 } }
            if unit(next) == .colon {
                let after = unit(next + 1)
                // "a:hover", "https://…" in a settings file or a stylesheet.
                if grammar.dashedWords { return after == 0 || after.isSpace }
                return after != .colon && after != .equals && after != .slash
            }
            return grammar.equalsKeys && lineStart && unit(next) == .equals
        }

        private mutating func quoted(to end: Int, _ grammar: Grammar) {
            let isKey = grammar.dialect != .sql && grammar.dialect != .shell && isKey(to: end, grammar, quoted: true)
            take(isKey || (grammar.dialect == .sql && units[at] == .backtick) ? .key : .string, to: end)
        }

        private mutating func mark(_ c: UInt16, _ grammar: Grammar) {
            let next = unit(at + 1)
            switch c {
            case .backslash:
                // What it escapes opens nothing.
                return take(.plain, to: min(at + 2, units.count))
            case .dollar where grammar.dialect == .shell:
                if next == .openBrace {
                    var end = at + 2
                    while end < units.count, units[end] != .closeBrace, units[end] != .newline { end += 1 }
                    return take(.key, to: min(end + 1, units.count))
                }
                if next.isWord {
                    var end = at + 2
                    while unit(end).isWord { end += 1 }
                    return take(.key, to: end)
                }
                // "$?", "$@", "$#": one variable, not a comment.
                if next == .hash || next == .question || next == .at || next == .star { return take(.key, to: at + 2) }
            case .dash where grammar.dialect == .shell && (at == 0 || unit(at - 1).isBlank) && (next.isWord || next == .dash):
                var end = at + 1
                while unit(end).isWord || unit(end) == .dash { end += 1 }
                return take(.key, to: end)
            case .dash where grammar.dialect == .json && next.isDigit:
                return take(.number, to: numberEnd(at + 1))
            case .at where grammar.dialect == .generic && next.isWord,
                 .hash where grammar.directives && next.isWord && before != .dot:
                // "@MainActor", "#include".
                var end = at + 2
                while unit(end).isWord { end += 1 }
                return take(.keyword, to: end)
            default:
                break
            }
            // A shell's paths and options are full of marks that mean nothing.
            let isMark = grammar.dialect == .shell ? Self.shellMarks.contains(c) : c.isMark
            take(isMark ? .punctuation : .plain, to: at + 1)
        }

        private static let shellMarks = Array("|&;<>(){}[]=".utf16)

        /// "42", "0xFF", "1_000", "3.14", "6.02e23", "10px"; "0..<5" and
        /// "1.max" stop at the dot.
        private func numberEnd(_ start: Int) -> Int {
            let hex = units[start] == .zero && (unit(start + 1) | 0x20) == .x
            var end = start + 1
            while end < units.count {
                let c = units[end]
                if c.isWord || (c == .dot && unit(end + 1).isDigit) {
                    end += 1
                } else if c == .plus || c == .dash, !hex, (units[end - 1] | 0x20) == .e, unit(end + 1).isDigit {
                    end += 1
                } else {
                    break
                }
            }
            return end
        }

        // MARK: Comments and strings

        private func lineEnd(_ start: Int) -> Int {
            var end = start
            while end < units.count, units[end] != .newline { end += 1 }
            return end
        }

        private func commentEnd(_ grammar: Grammar) -> Int? {
            let next = unit(at + 1)
            switch units[at] {
            case .slash where grammar.comments.contains(.block) && next == .star:
                // Never closed: a copy that stops inside it.
                var end = at + 2
                var depth = 1
                while end < units.count {
                    if units[end] == .star, unit(end + 1) == .slash {
                        depth -= 1
                        end += 2
                        if depth == 0 { return end }
                    } else if grammar.nestedComments, units[end] == .slash, unit(end + 1) == .star {
                        depth += 1
                        end += 2
                    } else {
                        end += 1
                    }
                }
                return units.count
            // Not the one in "https://".
            case .slash where grammar.comments.contains(.slashes) && next == .slash && unit(at - 1) != .colon:
                return lineEnd(at)
            case .dash where grammar.comments.contains(.dashes) && next == .dash:
                return lineEnd(at)
            case .hash where grammar.comments.contains(.hash) && (at == 0 || unit(at - 1).isSpace || unit(at - 1) == .semicolon):
                // In a language not known, "#include" and "#fff" are no comment.
                guard !grammar.directives || next.isBlank || next == .bang else { return nil }
                return lineEnd(at)
            default:
                return nil
            }
        }

        private mutating func quotedEnd(_ grammar: Grammar) -> Int? {
            // "don't", "l'été": an apostrophe. Letters before a string are
            // read with it (`word`).
            if units[at] == .apostrophe, unit(at - 1).isWord { return nil }
            return quotedEnd(grammar, from: at)
        }

        /// Where the string that opens at `start` ends; nil when none does.
        private mutating func quotedEnd(_ grammar: Grammar, from start: Int) -> Int? {
            var open = start
            while unit(open) == .hash, open - start < 5 { open += 1 }
            let hashes = open - start
            let quote = unit(open)
            if hashes > 0 {
                guard grammar.rawStrings, quote == .quote, hashes <= 4 else { return nil }
                return overLines(quote, hashes) { $0.rawEnd(from: open + 1, hashes: hashes) } ?? lineEnd(open)
            }
            switch quote {
            case .quote:
                break
            case .apostrophe:
                if grammar.quoteIsCharacter { return characterEnd(open) }
                if grammar.dialect == .json { return nil }
            case .backtick:
                if !grammar.backtickStrings { return nil }
            default:
                return nil
            }
            if grammar.tripleQuotes, quote != .backtick, unit(open + 1) == quote, unit(open + 2) == quote {
                var end = open + 3
                while end < units.count {
                    if units[end] == .backslash { end += 2; continue }
                    if units[end] == quote, unit(end + 1) == quote, unit(end + 2) == quote { return end + 3 }
                    end += 1
                }
                return units.count
            }
            // A shell's '…' and SQL's strings take a backslash as it is.
            let escapes = grammar.dialect != .sql && !(grammar.dialect == .shell && quote == .apostrophe)
            let end = quote == .backtick || grammar.longStrings
                ? overLines(quote) { $0.closing(quote, from: open + 1, overLines: true, escapes: escapes, interpolates: grammar.interpolates) }
                : closing(quote, from: open + 1, overLines: false, escapes: escapes, interpolates: grammar.interpolates)
            // Never closed: to the end of its line, not of the text.
            return end ?? lineEnd(open)
        }

        /// `search` for what closes a string over lines, once it is known
        /// not to be there never again.
        private mutating func overLines(_ quote: UInt16, _ hashes: Int = 0, search: (inout Lexer) -> Int?) -> Int? {
            let opened = UInt32(quote) << 8 | UInt32(hashes)
            guard !unclosed.contains(opened) else { return nil }
            let end = search(&self)
            if end == nil { unclosed.append(opened) }
            return end
        }

        /// Just after the `quote` that closes; nil when none does.
        private mutating func closing(_ quote: UInt16, from start: Int, overLines: Bool, escapes: Bool, interpolates: Bool) -> Int? {
            var end = start
            defer { readAhead += end - start }
            while end < units.count {
                let c = units[end]
                if c == quote { return end + 1 }
                if c == .newline, !overLines { return nil }
                if c == .backslash, escapes {
                    if interpolates, unit(end + 1) == .openParen, let after = balancedEnd(end + 1, .openParen, .closeParen, overLines: overLines) {
                        end = after
                        continue
                    }
                    // An escaped end of line still ends a one-line string's line.
                    if unit(end + 1) == .newline, !overLines { return nil }
                    end += 2
                } else if c == .dollar, quote == .backtick, unit(end + 1) == .openBrace, let after = balancedEnd(end + 1, .openBrace, .closeBrace, overLines: overLines) {
                    end = after
                } else {
                    end += 1
                }
            }
            return nil
        }

        /// Past the code inside a string, "\(…)" or "${…}", quotes and
        /// all; nil when it does not close: before its line ends in a
        /// one-line string, soon in one over lines. What was read for
        /// nothing is not read again: one that opens there is plain text.
        private mutating func balancedEnd(_ start: Int, _ open: UInt16, _ close: UInt16, overLines: Bool) -> Int? {
            guard start >= unbalanced else { return nil }
            let limit = overLines ? min(units.count, start + 2_000) : units.count
            var depth = 0
            var index = start
            defer { readAhead += index - start }
            while index < limit, overLines || units[index] != .newline {
                if units[index] == open { depth += 1 }
                if units[index] == close {
                    depth -= 1
                    if depth == 0 { return index + 1 }
                }
                index += 1
            }
            unbalanced = index
            return nil
        }

        /// #"…"#: ends at a quote with as many "#" after it.
        private mutating func rawEnd(from start: Int, hashes: Int) -> Int? {
            var end = start
            defer { readAhead += end - start }
            while end < units.count {
                if units[end] == .quote, (1...hashes).allSatisfy({ unit(end + $0) == .hash }) { return end + 1 + hashes }
                end += 1
            }
            return nil
        }

        /// 'a', '\n', '\u{1F600}'; nil for a Rust lifetime ('a).
        private func characterEnd(_ start: Int) -> Int? {
            if unit(start + 1) == .backslash {
                for index in (start + 3)..<(start + 14) where unit(index) == .apostrophe { return index + 1 }
                return nil
            }
            // Two units for an emoji.
            for index in [start + 2, start + 3] where unit(index) == .apostrophe && (index == start + 2 || unit(start + 1) > 0x7F) { return index + 1 }
            return nil
        }
    }

    // MARK: - Grammars

    struct Comments: OptionSet {
        let rawValue: UInt8
        static let slashes = Comments(rawValue: 1)
        static let block = Comments(rawValue: 2)
        static let hash = Comments(rawValue: 4)
        static let dashes = Comments(rawValue: 8)
    }

    /// How one language, or a family of them, is read.
    struct Grammar: Sendable {
        var dialect = Dialect.generic
        var comments: Comments = [.slashes, .block]
        var words: [Word: Kind] = [:]
        var ignoresCase = false
        var nestedComments = false
        var tripleQuotes = false
        var rawStrings = false
        var backtickStrings = false
        /// "…" and '…' go over lines.
        var longStrings = false
        /// The letters written against a string: r"…", f'…', b"…".
        var stringPrefixes = Array("rRbBfFuU".utf16)
        /// "\(…)" in a string is code.
        var interpolates = false
        /// '…' is one character (C, Rust), not a string.
        var quoteIsCharacter = false
        /// "#include", "#if".
        var directives = false
        /// "font-size", "runs-on" are one word.
        var dashedWords = false
        /// "name = value" at a line's start names a key (TOML, .env).
        var equalsKeys = false
        var capitalsAreTypes = true

        /// The grammar for a language's name; without one, told from the
        /// text. nil: nothing is colored.
        static func of(_ language: String?, units: [UInt16]) -> Grammar? {
            let name = (language ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            if name.isEmpty { return sniffed(units) }
            if uncolored.contains(name) { return nil }
            return named[name] ?? unknown
        }

        /// A few signs at the start of the text, cheap enough for each
        /// key of the history: brackets then a string for JSON, a shebang
        /// or a "$ " prompt for a shell, a statement's first word for SQL,
        /// then lines shaped as code.
        private static func sniffed(_ units: [UInt16]) -> Grammar? {
            guard let first = units.firstIndex(where: { !$0.isSpace }) else { return nil }
            let head = String(decoding: units[first..<min(units.count, first + 400)], as: UTF16.self)
            let start = units[first]
            // Markup and a diff, named or not (`uncolored`).
            if start == .openAngle, let next = head.dropFirst().first, next.isLetter || "!?/".contains(next) { return nil }
            let lines = head.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            if ["diff --git ", "--- ", "+++ "].contains(where: head.hasPrefix) || lines.contains(where: { $0.hasPrefix("@@ ") || $0.hasPrefix("diff --git ") }) {
                return nil
            }
            if start == .openBrace || start == .openBracket {
                let inside = head.dropFirst().drop { $0.isWhitespace || $0 == "{" || $0 == "[" }
                if let quote = inside.first, quote == "\"" {
                    let name = inside.dropFirst().prefix { $0 != "\"" && !$0.isNewline }
                    let after = inside.dropFirst(name.count + 2).drop(while: \.isWhitespace)
                    if after.first == ":" || (start == .openBracket && (after.first == "," || after.first == "]")) { return json }
                }
            }
            if head.hasPrefix("$ ") { return shell }
            if head.hasPrefix("#!") { return head.prefix { !$0.isNewline }.contains("sh") ? shell : unknown }
            let word = String(head.prefix { $0.isLetter })
            if ["select", "insert", "update", "delete", "create", "alter", "with"].contains(word.lowercased()),
               word == word.uppercased() || head.contains(where: { ";=*".contains($0) }) {
                let words = head.uppercased().split(whereSeparator: \.isWhitespace)
                if words.contains(where: { ["FROM", "INTO", "SET", "TABLE", "INDEX", "VIEW", "AS"].contains($0) }) { return sql }
            }
            if ["brew", "git", "npm", "npx", "sudo", "cd", "curl", "export", "echo", "mkdir", "ssh", "docker", "pip"].contains(word),
               head.dropFirst(word.count).first == " ", !head.contains(";\n"), !head.contains("{"), !isSentence(lines[0]) { return shell }
            // Prose in a fence without a name keeps its one color.
            return isCode(lines) ? unknown : nil
        }

        /// "git is great at this."
        private static func isSentence(_ line: String) -> Bool {
            guard let last = line.last, ".?!".contains(last) else { return false }
            return line.dropLast().last?.isLetter == true
        }

        /// Whether lines in no language told are code: a third of them
        /// shaped as only code is. One mark in a sentence ("?a=b" in a
        /// link, "{name}") says nothing.
        private static func isCode(_ lines: [String]) -> Bool {
            guard let first = lines.first else { return false }
            if first.hasPrefix("//") || first.hasPrefix("/*") || first.hasPrefix("#!") { return true }
            return lines.filter(isCodeLine).count * 3 >= lines.count
        }

        private static let declares: Set<Substring> = [
            "let", "var", "const", "val", "static", "final", "public", "private", "export", "auto", "int", "float", "double", "char", "bool",
            "string", "String", "local", "mut", "unsigned", "long"
        ]
        private static let starts = ["func ", "fn ", "function ", "async function ", "#include ", "#define ", "#import ", "@import "]

        private static func isCodeLine(_ line: String) -> Bool {
            if line.hasSuffix("{") || line.hasPrefix("}") || line.hasPrefix("//") || line.hasPrefix("/*") { return true }
            if line.hasSuffix(";"), line.contains(where: { "=(".contains($0) }) || !line.contains(" ") { return true }
            if line.hasSuffix("}"), line.contains("{"), line.contains(where: { ";=".contains($0) }) { return true }
            if starts.contains(where: line.hasPrefix) { return true }
            if line.hasSuffix(":"), line == "else:" || line == "try:" || line.hasPrefix("def ") || line.hasPrefix("class ") { return true }
            // "print(x)", "a.b(c):": a call from the line's start to its end.
            if line.hasSuffix(")") || line.hasSuffix("):"), let open = line.firstIndex(of: "("), open != line.startIndex,
               line[..<open].allSatisfy({ $0.isLetter || $0.isNumber || "_.$@".contains($0) }) { return true }
            // "name = value", "let name: Type = value".
            guard let equals = line.firstIndex(of: "="), equals != line.startIndex else { return false }
            let named = line[..<equals].split(separator: " ")
            guard let name = named.first else { return false }
            return declares.contains(name) || (named.count == 1 || (named.count == 2 && named[1].allSatisfy { ":+-*/|&".contains($0) }))
                && name.first.map { $0.isLetter || "_$@".contains($0) } == true
                && name.allSatisfy { $0.isLetter || $0.isNumber || "_.$@[]+-:".contains($0) }
        }

        /// Said to be text, or in a grammar of their own that would read
        /// wrong here (markup's words are prose, a diff has two sides).
        private static let uncolored: Set<String> = [
            "text", "txt", "plain", "plaintext", "none", "output", "log", "markdown", "md", "diff", "patch", "csv",
            "html", "xml", "svg", "xhtml", "tex", "latex", "mermaid"
        ]

        static let json = Grammar(dialect: .json, words: vocabulary("true false null"), stringPrefixes: [], capitalsAreTypes: false)
        static let sql = Grammar(dialect: .sql, comments: [.dashes, .block], words: vocabulary(Words.sql, types: Words.sqlTypes), ignoresCase: true,
                                 backtickStrings: true, longStrings: true, stringPrefixes: Array("eEnNbBxX".utf16), capitalsAreTypes: false)
        static let shell = Grammar(dialect: .shell, comments: .hash, words: vocabulary(Words.shell), longStrings: true, stringPrefixes: [],
                                   capitalsAreTypes: false)

        /// A language not known: every family's words but the ones names
        /// are full of ("data", "map", "type").
        static let unknown = Grammar(comments: [.slashes, .block, .hash], words: vocabulary(Words.common, Words.unknown, types: Words.types),
                                     tripleQuotes: true, rawStrings: true, backtickStrings: true, interpolates: true, directives: true)

        private static let named: [String: Grammar] = {
            func family(_ words: String..., types: String = "") -> [Word: Kind] {
                vocabulary(Words.common, words.joined(separator: " "), types: Words.types + " " + types)
            }
            let c = Grammar(words: family(Words.cFamily), tripleQuotes: true, quoteIsCharacter: true, directives: true)
            let css = Grammar(comments: .block, dashedWords: true, capitalsAreTypes: false)
            var scss = css
            scss.comments = [.slashes, .block]
            let families: [(String, Grammar)] = [
                ("swift", Grammar(words: family(Words.swift), nestedComments: true, tripleQuotes: true, rawStrings: true, interpolates: true,
                                  directives: true)),
                ("rust rs", Grammar(words: family(Words.rust), nestedComments: true, rawStrings: true, longStrings: true, quoteIsCharacter: true)),
                ("go golang", Grammar(words: family(Words.go, types: "error rune"), backtickStrings: true, quoteIsCharacter: true)),
                ("javascript js jsx mjs cjs node typescript ts tsx", Grammar(words: family(Words.script), backtickStrings: true)),
                ("c h cpp c++ cc hpp cxx objc objective-c objectivec objective-c++ m mm java cs csharp c# dart glsl metal", c),
                ("kotlin kt kts scala groovy", Grammar(words: family(Words.kotlin), nestedComments: true, tripleQuotes: true, quoteIsCharacter: true)),
                ("python py python3 ipython", Grammar(comments: .hash, words: vocabulary(Words.python, types: Words.types + " list dict tuple set bytes"),
                                                     tripleQuotes: true)),
                ("ruby rb elixir ex", Grammar(comments: .hash, words: family(Words.ruby), longStrings: true)),
                ("php", Grammar(comments: [.slashes, .block, .hash], words: family(Words.cFamily, "echo foreach use fn match"), longStrings: true)),
                ("lua haskell hs", Grammar(comments: .dashes, words: vocabulary(Words.lua))),
                ("css", css), ("scss sass less", scss),
                ("yaml yml toml ini conf env dotenv properties",
                 Grammar(comments: .hash, words: vocabulary("true false null yes no on off"), tripleQuotes: true, dashedWords: true, equalsKeys: true,
                         capitalsAreTypes: false)),
                ("json jsonc json5 jsonl ndjson geojson", json),
                ("sql postgres postgresql psql mysql sqlite plsql tsql", sql),
                ("shell sh bash zsh fish console terminal shellscript shell-session dockerfile docker makefile make", shell)
            ]
            var named: [String: Grammar] = [:]
            for (names, grammar) in families { for name in names.split(separator: " ") { named[String(name)] = grammar } }
            return named
        }()

        private static func vocabulary(_ keywords: String..., types: String = "") -> [Word: Kind] {
            var words: [Word: Kind] = [:]
            for word in types.split(separator: " ") { words[Word(word)] = .type }
            for word in keywords.joined(separator: " ").split(separator: " ") { words[Word(word)] = .keyword }
            return words
        }
    }

    /// A word of up to 16 ASCII characters in two integers: looked up in a
    /// vocabulary without making a string of it. Longer, or in other
    /// letters, it is equal to none there.
    struct Word: Hashable, Sendable {
        private var low: UInt64 = 0
        private var high: UInt64 = 0
        private var count: UInt8 = 0

        init() {}

        init(_ text: Substring) {
            for unit in text.utf16 { append(unit) }
            assert(text.utf16.count <= 16 && text.utf8.count == text.utf16.count, "\(text) is no word a vocabulary can hold")
        }

        mutating func append(_ unit: UInt16) {
            guard count < 16, unit < 0x80 else {
                count = .max
                return
            }
            if count < 8 { low |= UInt64(unit) << (UInt64(count) * 8) } else { high |= UInt64(unit) << (UInt64(count - 8) * 8) }
            count += 1
        }

        /// Bit 5 makes a capital small and leaves a digit as it is ("_"
        /// becomes a character no vocabulary has).
        var lowercased: Word {
            var word = self
            word.low |= (low & 0x4040_4040_4040_4040) >> 1
            word.high |= (high & 0x4040_4040_4040_4040) >> 1
            return word
        }
    }

    private enum Words {
        static let common = """
            if else for while do switch case default break continue return import class struct enum const static public private protected \
            var let func function this self super new throw throws try catch finally true false null nil async await yield in is as void \
            interface extends implements
            """
        static let swift = """
            guard defer extension protocol actor init deinit subscript typealias associatedtype where some any inout mutating nonmutating \
            override final lazy weak unowned rethrows repeat fallthrough internal fileprivate open nonisolated isolated sending consuming \
            borrowing indirect convenience required willSet didSet Self
            """
        static let rust = "fn impl trait mod use pub crate mut ref match loop move dyn unsafe where extern type Self macro_rules"
        static let go = "package type map chan go defer select range fallthrough goto iota"
        static let script = "export from of typeof instanceof delete undefined debugger declare readonly keyof satisfies abstract namespace"
        static let cFamily = """
            typedef union extern volatile register sizeof goto inline template typename namespace using virtual override operator friend \
            constexpr nullptr explicit delete auto package final abstract synchronized instanceof foreach readonly internal NULL YES NO
            """
        static let kotlin = "fun val when object companion data sealed override open internal package lateinit inline trait def typealias init by"
        static let unknown = """
            guard defer extension protocol init where override final weak inout fallthrough internal fn impl trait pub mut package export \
            typeof instanceof undefined readonly typedef extern sizeof template typename namespace using virtual constexpr nullptr abstract \
            def elif except lambda None True False NULL
            """
        static let python = """
            def class if elif else for while break continue return import from as with try except finally raise pass lambda yield global \
            nonlocal assert del in is not and or None True False async await match case self
            """
        static let ruby = """
            def end elsif unless until begin rescue ensure module require require_relative attr_accessor attr_reader puts then and or not \
            defmodule defp fn raise
            """
        static let lua = "and break do else elseif end false for function if in local nil not or repeat return then true until while where let import module data"
        static let types = """
            int long short char float double bool boolean string number unsigned signed byte size_t i8 i16 i32 i64 i128 isize u8 u16 u32 u64 \
            u128 usize f32 f64 str int8 int16 int32 int64 uint uint8 uint16 uint32 uint64 int8_t int16_t int32_t int64_t uint8_t uint16_t \
            uint32_t uint64_t float32 float64
            """
        static let sql = """
            select from where insert into values update set delete create alter drop table index view database schema join left right inner \
            outer full cross on using as and or not in is null like ilike between exists case when then else end order by group having \
            limit offset distinct union all intersect except primary key foreign references unique default check constraint begin commit \
            rollback transaction with recursive returning asc desc if add column cascade trigger function returns language replace explain \
            analyze true false over partition grant revoke to conflict nothing do
            """
        static let sqlTypes = """
            int integer bigint smallint serial bigserial text varchar char boolean bool date time timestamp timestamptz interval numeric \
            decimal real float double precision json jsonb uuid blob bytea
            """
        static let shell = """
            if then elif else fi for in do done while until case esac function select return break continue exit export local readonly \
            declare unset set shift source alias eval exec trap echo printf read cd sudo true false
            """
    }
}

// MARK: - UTF-16 units

private extension UInt16 {
    static let tab: UInt16 = 0x09, newline: UInt16 = 0x0A, carriageReturn: UInt16 = 0x0D, space: UInt16 = 0x20
    static let bang: UInt16 = 0x21, quote: UInt16 = 0x22, hash: UInt16 = 0x23, dollar: UInt16 = 0x24, apostrophe: UInt16 = 0x27
    static let openParen: UInt16 = 0x28, closeParen: UInt16 = 0x29, star: UInt16 = 0x2A, plus: UInt16 = 0x2B, comma: UInt16 = 0x2C
    static let dash: UInt16 = 0x2D, dot: UInt16 = 0x2E, slash: UInt16 = 0x2F, zero: UInt16 = 0x30, colon: UInt16 = 0x3A
    static let semicolon: UInt16 = 0x3B, equals: UInt16 = 0x3D, question: UInt16 = 0x3F, at: UInt16 = 0x40, openBracket: UInt16 = 0x5B
    static let backslash: UInt16 = 0x5C, underscore: UInt16 = 0x5F, backtick: UInt16 = 0x60, e: UInt16 = 0x65, x: UInt16 = 0x78
    static let openAngle: UInt16 = 0x3C, openBrace: UInt16 = 0x7B, closeBrace: UInt16 = 0x7D

    var isDigit: Bool { self &- 0x30 < 10 }
    var isUpper: Bool { self &- 0x41 < 26 }
    var isLower: Bool { self &- 0x61 < 26 }
    var isBlank: Bool { self == .space || self == .tab }
    var isSpace: Bool { isBlank || self == .newline || self == .carriageReturn }
    /// A letter, a digit, "_", or anything past ASCII (é, 漢, an emoji's halves).
    var isWord: Bool { (self | 0x20) &- 0x61 < 26 || isDigit || self == .underscore || self > 0x7F }
    /// ASCII's marks.
    var isMark: Bool { self > .space && self < 0x7F && !isWord }
}
