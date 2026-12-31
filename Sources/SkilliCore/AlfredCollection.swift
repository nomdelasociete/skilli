import Foundation

/// Alfred's `.alfredsnippets`: a zip of one JSON file per snippet, and an
/// `info.plist` that may give the collection's keywords a prefix and a
/// suffix (Alfred keeps them out of each keyword).
enum AlfredCollection {
    static func contents(_ data: Data) throws -> ImportContents {
        var zip = try ImportZip(data, limit: ImportFile.largestUnpacked)
        // What the Finder adds to a zip it makes is not Alfred's.
        let files = zip.entries.filter { !$0.name.hasPrefix("__MACOSX/") && !$0.name.hasSuffix("/") }
        var prefix = ""
        var suffix = ""
        if let info = files.first(where: { ($0.name as NSString).lastPathComponent == "info.plist" }) {
            guard let root = try? PropertyListSerialization.propertyList(from: zip.read(info), format: nil) as? [String: Any] else {
                throw ImportFailure.damaged
            }
            prefix = root["snippetkeywordprefix"] as? String ?? ""
            suffix = root["snippetkeywordsuffix"] as? String ?? ""
        }
        let snippets = files.filter { $0.name.lowercased().hasSuffix(".json") }
        guard !snippets.isEmpty else { throw ImportFailure.unknown }
        try ImportBudget.check(snippets.count)
        var contents = ImportContents(source: .alfred)
        var budget = ImportBudget()
        for file in snippets {
            let name = (file.name as NSString).lastPathComponent
            let json = try zip.read(file)
            guard let root = try? ImportFile.json(json) as? [String: Any], var snippet = snippet(root) else {
                try budget.add(name)
                contents.skipped.append(.init(kind: .snippet, name: ImportText.name(name, or: ""), reason: .unreadable))
                continue
            }
            // Counted before it is made: a prefix of megabytes on thousands
            // of keywords would take all the memory there is.
            let isWrapped = !snippet.keyword.isEmpty
            try budget.add(snippet.name, snippet.text, snippet.keyword, isWrapped ? prefix : "", isWrapped ? suffix : "")
            if isWrapped { snippet.keyword = prefix + snippet.keyword + suffix }
            contents.snippets.append(snippet)
        }
        return contents
    }

    /// `{"alfredsnippet": {name, keyword, snippet, dontautoexpand}}`.
    static func snippet(_ root: [String: Any]) -> ImportContents.SnippetItem? {
        guard let item = root["alfredsnippet"] as? [String: Any], let text = item["snippet"] as? String else { return nil }
        return .init(name: ImportText.name(item["name"] as? String, or: text), keyword: item["keyword"] as? String ?? "", text: text,
                     expands: (item["dontautoexpand"] as? NSNumber)?.boolValue != true)
    }
}
