import Foundation

/// Espanso's match files (`match/base.yml`): the plain matches, a trigger
/// and what replaces it. Not a YAML reader: the shapes Espanso's own files
/// use (quoted, plain, `|` and `>` texts, a list of triggers), and what a
/// match asks beyond them (variables, forms, images) is left out by name
/// instead of typed wrong.
enum EspansoMatches {
    /// What a match may say that changes nothing here.
    private static let ignored: Set<String> = ["word", "left_word", "right_word", "propagate_case", "uppercase_style", "force_mode",
                                               "force_clipboard", "search_terms", "paragraph", "comment"]
    /// What a match says that is read; of the rest, only its name.
    private static let read: Set<String> = ["trigger", "triggers", "label", "replace"]
    /// Where Espanso puts the caret.
    private static let cursor = "$|$"

    static func isOne(_ text: String) -> Bool {
        lines(text).contains(where: isStart)
    }

    static func contents(_ text: String) throws -> ImportContents {
        let lines = lines(text)
        guard let start = lines.firstIndex(where: isStart) else { throw ImportFailure.unknown }
        var contents = ImportContents(source: .espanso)
        var budget = ImportBudget()
        for item in try items(Array(lines[(start + 1)...])) { try add(item, to: &contents, &budget) }
        return contents
    }

    private static func lines(_ text: String) -> [Substring] {
        ImportText.lines(text).split(separator: "\n", omittingEmptySubsequences: false)
    }

    private static func isStart(_ line: Substring) -> Bool {
        line.hasPrefix("matches:") && isBlank(line.dropFirst("matches:".count))
    }

    /// Nothing, or a comment.
    private static func isBlank(_ line: Substring) -> Bool {
        line.first { $0 != " " && $0 != "\t" }.map { $0 == "#" } ?? true
    }

    private static func indent(_ line: Substring) -> Int {
        line.prefix { $0 == " " }.count
    }

    /// Each match's lines, its dash turned into a space: `key: value` at
    /// one indent, what belongs to a key deeper.
    private static func items(_ lines: [Substring]) throws -> [[Substring]] {
        var items: [[Substring]] = []
        var dash: Int?
        for line in lines {
            if line.allSatisfy(\.isWhitespace) {
                if !items.isEmpty { items[items.count - 1].append("") }
                continue
            }
            let indent = indent(line)
            let rest = line.dropFirst(indent)
            // YAML allows no tab there.
            guard rest.first != "\t" else { throw ImportFailure.damaged }
            if rest.hasPrefix("#"), dash.map({ indent <= $0 }) ?? true { continue }
            if rest == "-" || rest.hasPrefix("- "), dash == nil || dash == indent {
                dash = indent
                try ImportBudget.check(items.count + 1)
                items.append([Substring(String(repeating: " ", count: indent + 1) + rest.dropFirst())])
                continue
            }
            guard let dash else { throw ImportFailure.damaged }
            // The next key of the file: the matches are over.
            guard indent > dash else { break }
            items[items.count - 1].append(line)
        }
        return items
    }

    private enum Value {
        case text(String)
        case list([String])
        /// A shape this reader does not take.
        case other
    }

    private static func add(_ item: [Substring], to contents: inout ImportContents, _ budget: inout ImportBudget) throws {
        var values: [String: Value] = [:]
        // Its lists count as they are read, on top of the matches before
        // it; each trigger is counted for good below, with its text.
        var reading = budget
        for (key, value) in try fields(item, &reading) { values[key] = value }
        guard !values.isEmpty else { return }
        var triggers: [String] = []
        if case .text(let trigger)? = values["trigger"] { triggers = [trigger] }
        if case .list(let list)? = values["triggers"] { triggers = list }
        var label: String?
        if case .text(let text)? = values["label"] { label = text }
        func skip(_ reason: ImportPlan.Reason) throws {
            let name = ImportText.name(label ?? triggers.first, or: "A match")
            try budget.add(name)
            contents.skipped.append(.init(kind: .snippet, name: name, reason: reason))
        }
        let known = ignored.union(read)
        if let asked = values.keys.sorted().first(where: { !known.contains($0) }) { return try skip(.needs("Espanso's “\(asked)”")) }
        guard !triggers.isEmpty, case .text(let replace)? = values["replace"] else { return try skip(.unreadable) }
        // A variable of the file itself (`global_vars`).
        guard replace.range(of: #"\{\{[^{}\n]+\}\}"#, options: .regularExpression) == nil else { return try skip(.needs("Espanso's variables")) }
        var text = replace
        if let caret = text.range(of: cursor) { text.replaceSubrange(caret, with: Snippet.cursorToken) }
        // One snippet a trigger: a keyword is a snippet's own here.
        let name = ImportText.name(label, or: text)
        for trigger in triggers {
            try budget.add(name, trigger, text)
            contents.snippets.append(.init(name: name, keyword: trigger, text: text))
        }
    }

    private static func fields(_ item: [Substring], _ budget: inout ImportBudget) throws -> [(String, Value)] {
        guard let first = item.firstIndex(where: { !isBlank($0) }) else { return [] }
        let level = indent(item[first])
        var fields: [(String, Value)] = []
        var index = first
        while index < item.count {
            let line = item[index]
            index += 1
            if isBlank(line) { continue }
            let body = line.dropFirst(level)
            guard indent(line) == level, let colon = body.firstIndex(of: ":"),
                  body[colon...].dropFirst().first.map({ $0 == " " }) ?? true
            else {
                // Neither a key nor under one: a shape not read here.
                fields.append((String(line.trimmingCharacters(in: .whitespaces).prefix(20)), .other))
                continue
            }
            let key = body[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            let written = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // What is deeper belongs to this key; so does a list's dash at
            // its own level.
            var under: [Substring] = []
            while index < item.count, item[index].isEmpty || indent(item[index]) > level || item[index].dropFirst(level).hasPrefix("- ") {
                under.append(item[index])
                index += 1
            }
            fields.append((key, read.contains(key) ? try value(written, under: under, &budget) : .other))
        }
        return fields
    }

    private static func value(_ written: String, under: [Substring], _ budget: inout ImportBudget) throws -> Value {
        if let style = written.first, style == "|" || style == ">" { return block(written, under) }
        let under = under.filter { !isBlank($0) }
        if written.isEmpty || written.hasPrefix("#") {
            var items: [String] = []
            for line in under {
                let line = line.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("- "), let text = scalar(line.dropFirst(2).trimmingCharacters(in: .whitespaces)) else { return .other }
                try budget.add(text)
                items.append(text)
            }
            return items.isEmpty ? .other : .list(items)
        }
        // A text that goes on over the next lines: not read.
        guard under.isEmpty else { return .other }
        if written.hasPrefix("[") { return try flow(written, &budget).map(Value.list) ?? .other }
        if let first = written.first, "{&*!%@`".contains(first) { return .other }
        return scalar(written).map(Value.text) ?? .other
    }

    /// `"a\nb"`, `'it''s'`, or plain, a comment after it left out.
    private static func scalar(_ written: String) -> String? {
        guard let (text, rest) = leading(Substring(written), until: []) else { return nil }
        return isBlank(rest) ? text : nil
    }

    /// `[":a", ":b"]`
    private static func flow(_ written: String, _ budget: inout ImportBudget) throws -> [String]? {
        var rest = Substring(written).dropFirst()
        var items: [String] = []
        while true {
            rest = rest.drop { $0 == " " }
            if rest.first == "]" { break }
            guard let (text, after) = leading(rest, until: [",", "]"]) else { return nil }
            try budget.add(text)
            items.append(text)
            rest = after.drop { $0 == " " }
            if rest.first == "," { rest = rest.dropFirst() } else if rest.first != "]" { return nil }
        }
        return isBlank(rest.dropFirst()) ? items : nil
    }

    /// The text at the start of `written`, and what follows it.
    private static func leading(_ written: Substring, until ends: Set<Character>) -> (String, Substring)? {
        switch written.first {
        case "'":
            var text = ""
            var rest = written.dropFirst()
            while let quote = rest.firstIndex(of: "'") {
                text += rest[..<quote]
                rest = rest[rest.index(after: quote)...]
                guard rest.first == "'" else { return (text, rest) }
                text += "'"
                rest = rest.dropFirst()
            }
            return nil
        case "\"":
            return quoted(written.dropFirst())
        default:
            var end = written.startIndex
            while end < written.endIndex, !ends.contains(written[end]) {
                // " #" starts a comment.
                if written[end] == "#", end > written.startIndex, written[written.index(before: end)] == " " { break }
                end = written.index(after: end)
            }
            return (written[..<end].trimmingCharacters(in: .whitespaces), written[end...])
        }
    }

    private static func quoted(_ written: Substring) -> (String, Substring)? {
        var text = ""
        var rest = written
        while let character = rest.popFirst() {
            if character == "\"" { return (text, rest) }
            guard character == "\\" else {
                text.append(character)
                continue
            }
            switch rest.popFirst() {
            case "n": text += "\n"
            case "t": text += "\t"
            case "r": text += "\r"
            case "\"": text += "\""
            case "\\": text += "\\"
            case "/": text += "/"
            case " ": text += " "
            case let kind?:
                guard let length = ["x": 2, "u": 4, "U": 8][kind], rest.count >= length,
                      let code = UInt32(rest.prefix(length), radix: 16), let scalar = Unicode.Scalar(code) else { return nil }
                text.unicodeScalars.append(scalar)
                rest = rest.dropFirst(length)
            case nil: return nil
            }
        }
        return nil
    }

    /// `|` keeps the lines, `>` joins them; `-` drops the last new line,
    /// `+` keeps them all.
    private static func block(_ written: String, _ under: [Substring]) -> Value {
        let style = written.prefix { $0 != " " }
        // `|2`, an indent said: not read.
        guard ["|", "|-", "|+", ">", ">-", ">+"].contains(style), isBlank(Substring(written.dropFirst(style.count))) else { return .other }
        guard let level = under.first(where: { !$0.isEmpty }).map(indent) else { return .text("") }
        guard under.allSatisfy({ $0.isEmpty || indent($0) >= level }) else { return .other }
        let lines = under.map { String($0.dropFirst(level)) }
        var text = ""
        if style.hasPrefix("|") {
            text = lines.joined(separator: "\n")
        } else {
            for line in lines {
                if line.isEmpty { text += "\n" } else { text += (text.isEmpty || text.hasSuffix("\n") ? "" : " ") + line }
            }
        }
        if !style.hasSuffix("+") {
            while text.hasSuffix("\n") { text.removeLast() }
            if !style.hasSuffix("-"), !text.isEmpty { text += "\n" }
        }
        return .text(text)
    }
}

/// Snippets in a table (CSV, TSV): with a first row that names the columns
/// (name, keyword, text and their usual other names), else keyword and
/// text, or name, keyword and text.
enum SnippetTable {
    private static let names: Set<String> = ["name", "title", "label", "nom", "titre", "description"]
    private static let keywords: Set<String> = ["keyword", "shortcut", "trigger", "abbreviation", "abbr", "mot-cle", "raccourci"]
    private static let texts: Set<String> = ["text", "snippet", "content", "replace", "replacement", "phrase", "expansion", "texte", "contenu"]

    /// Nil when it is not one: no column named, and not called a table.
    static func contents(_ text: String, type: String) throws -> ImportContents? {
        let isTable = ["csv", "tsv"].contains(type)
        // Named columns say which mark separates them: Excel's French
        // tables use ";", which also starts many keywords.
        for mark in [",", "\t", ";"] as [Unicode.Scalar] {
            guard let first = try? rows(text, mark: mark, most: 1).first, first.count > 1 else { continue }
            let columns = first.map { CatalogEntry.fold($0.trimmingCharacters(in: .whitespaces)) }
            guard let content = columns.firstIndex(where: texts.contains) else { continue }
            let name = columns.firstIndex(where: names.contains)
            let keyword = columns.firstIndex(where: keywords.contains)
            guard name != nil || keyword != nil else { continue }
            return try contents(try rows(text, mark: mark).dropFirst(), name: name, keyword: keyword, text: content)
        }
        guard isTable else { return nil }
        let rows = try rows(text, mark: type == "tsv" ? "\t" : ",")
        guard let width = rows.first?.count, width == 2 || width == 3 else { throw ImportFailure.unknown }
        return try contents(rows[...], name: width == 3 ? 0 : nil, keyword: width - 2, text: width - 1)
    }

    private static func contents(_ rows: ArraySlice<[String]>, name: Int?, keyword: Int?, text: Int) throws -> ImportContents {
        func cell(_ row: [String], _ column: Int?) -> String? {
            column.flatMap { row.indices.contains($0) ? row[$0] : nil }
        }
        var budget = ImportBudget()
        return ImportContents(source: .table, snippets: try rows.map { row in
            let words = cell(row, text) ?? ""
            try budget.add(words, cell(row, keyword) ?? "")
            return .init(name: ImportText.name(cell(row, name), or: words.isEmpty ? cell(row, keyword) ?? "" : words),
                         keyword: cell(row, keyword) ?? "", text: words)
        })
    }

    /// RFC 4180: a field in quotes may hold the mark, new lines and
    /// doubled quotes. Empty rows are left out. `most`: only the first
    /// ones; without it, more than an import takes is refused as it is
    /// read (the names' row apart).
    static func rows(_ text: String, mark: Unicode.Scalar, most: Int? = nil) throws -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var inQuotes = false
        var wasQuoted = false
        func endField() {
            row.append(String(field))
            field = .init()
            wasQuoted = false
        }
        func endRow() {
            let alone = row.isEmpty && field.isEmpty && !wasQuoted
            endField()
            if !alone { rows.append(row) }
            row = []
        }
        var scalars = ImportText.lines(text).unicodeScalars.makeIterator()
        var next = scalars.next()
        while let scalar = next {
            next = scalars.next()
            if inQuotes {
                if scalar != "\"" {
                    field.append(scalar)
                } else if next == "\"" {
                    field.append(scalar)
                    next = scalars.next()
                } else {
                    inQuotes = false
                }
            } else if scalar == "\"", field.isEmpty, !wasQuoted {
                inQuotes = true
                wasQuoted = true
            } else if scalar == mark {
                endField()
                // No table of snippets is that wide.
                guard row.count < 1_000 else { throw ImportFailure.damaged }
            } else if scalar == "\n" {
                endRow()
                if let most, rows.count >= most { return rows }
                try ImportBudget.check(rows.count - 1)
            } else {
                field.append(scalar)
            }
        }
        guard !inQuotes else { throw ImportFailure.damaged }
        endRow()
        return rows
    }
}
