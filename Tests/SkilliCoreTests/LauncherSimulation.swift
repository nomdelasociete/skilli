import Foundation
import SkilliCore

extension Simulation {
    static var launcher: Simulation {
        Simulation(name: "launcher", alphabet: "aiv01ebmfkxrqpptdAVo", probes: [
            ("oversized second duration cannot be ignored", "o"),
            ("prefix, actions, filter and Escape twice", "aimkaxx"),
            ("refresh while filtering actions", "karxairb"),
            ("reassign alias and enter a volume", "A10V01V"),
            ("learn a prefix, decay and forget", "aipppbtpd"),
            ("stable tie on learned picks", "apqp"),
            ("argument boundaries", "V100V1V")
        ]) { trace in
            var field = ""
            var back: String?
            var actionsFor: String?
            var actionFilter = ""
            var aliases: [LauncherAlias] = []
            var learning = QueryLearning()
            var now = Date(timeIntervalSince1970: 0)
            var narrowing = SearchNarrowing()
            let names = ["Air Mail", "Aïr Drop", "Visit", "Violet", "📁 Archive"].map(FuzzyCandidate.init)
            let action = FuzzyCandidate("Archive")
            var rows = names
            var matches = Array(rows.indices)
            var item = "mail"

            for event in trace {
                switch event {
                case "x":
                    let escape = LauncherEscape.of(showingActions: actionsFor != nil, unfolded: false,
                                                   inMode: back != nil, back: back)
                    if actionsFor != nil {
                        if escape != .closeActions { return "Escape skipped actions" }
                        actionsFor = nil
                        actionFilter = ""
                    } else if let saved = back {
                        guard case .root(let text) = escape, text == saved else { return "lost root query" }
                        back = nil
                        field = text
                    } else {
                        if escape != .close { return "Escape at root" }
                        field = ""
                    }
                case "r": // results refreshed, possibly removing the action's row
                    rows = rows.count == names.count ? Array(names.dropFirst()) : names
                    narrowing.reset()
                case "k":
                    if let first = matches.first { actionsFor = rows[first].text }
                case _ where actionsFor != nil:
                    actionFilter.append(event)
                    let filter = FuzzyMatcher.Query(actionFilter)
                    if FuzzyMatcher.mayMatch(filter, action) != (FuzzyMatcher.score(filter, action) != nil) {
                        return "action filter"
                    }
                    continue
                case "a", "i", "v", "0", "1", "e":
                    field.append(event == "e" ? "é" : event)
                case "b":
                    if !field.isEmpty { field.removeLast() }
                case "m", "f":
                    guard back == nil else { continue }
                    let command: LauncherCommand.ID = event == "m" ? .searchMenus : .searchFiles
                    guard let prefix = LauncherPrefix.shown(for: command),
                          let mode = LauncherPrefix.mode(of: prefix.uppercased() + field),
                          mode.command == command, mode.rest == field else { return "prefix split" }
                    back = field
                    field = mode.rest
                case "A", "V":
                    let id = event == "A" ? "catalog.timer" : "catalog.volume"
                    aliases = LauncherAliases.setting(" Q ", id: id, title: id, in: aliases)
                    guard aliases.count == 1, LauncherAliases.exact("q", among: aliases)?.id == id,
                          let split = LauncherAliases.split("Q " + field, among: aliases),
                          split.alias.id == id, split.rest == field, let argument = LauncherArgument.of(id) else {
                        return "alias reassignment"
                    }
                    let text = argument.text(split.rest)
                    if text == nil && !field.isEmpty { return "argument dropped" }
                    if event == "V", field.allSatisfy(\.isNumber) {
                        let expected = Int(field).flatMap { (0...100).contains($0) ? $0 : nil }
                        if text.flatMap(VolumeRequest.parse) != expected { return "volume bounds" }
                    }
                case "o":
                    let value = "1h" + String(repeating: "9", count: 24)
                    guard let text = LauncherArgument.of("catalog.timer")?.text(value) else { return "missing timer" }
                    if TimerRequest.parse(text) != nil { return "oversized timer" }
                case "q": item = item == "mail" ? "visit" : "mail"
                case "d":
                    learning.forget(item: item)
                    if learning.picks(prefix: "", at: now)[item] != nil || learning.placeBoost(item: item, in: "editor", at: now) != 0 {
                        return "pick survived forget"
                    }
                case "p", "t":
                    let before = learning.boost(query: field, item: item, at: now)
                    if event == "p" {
                        learning.record(query: field, item: item, at: now)
                        learning.record(item: item, in: "editor", at: now)
                        let prefix = String(field.prefix(1))
                        if !prefix.isEmpty && learning.boost(query: prefix, item: item, at: now) == 0 {
                            return "missing learned prefix"
                        }
                    } else {
                        now.addTimeInterval(learning.halfLife)
                    }
                    let after = learning.boost(query: field, item: item, at: now)
                    if event == "p" && !field.isEmpty && (after == 0 || after < before) { return "learning decreased" }
                    if event == "t" && before > 1 && after >= before { return "pick did not decay" }
                    if learning.placeBoost(item: item, in: "editor", at: now) > QueryLearning.maxPlaceBoost ||
                        learning.hits.count > QueryLearning.maxQueries { return "learning cap" }
                    let ranked = learning.learnedItems(query: field, at: now)
                    if ranked.first(where: { $0.item == item })?.boost ?? 0 != after { return "learned rank" }
                    for (left, right) in zip(ranked, ranked.dropFirst()) {
                        if left.boost < right.boost || left.boost == right.boost && left.item >= right.item {
                            return "unstable learned tie"
                        }
                    }
                default: return "unknown event"
                }

                // Only edits, navigation and refreshes change the candidates.
                guard "aiv01ebmfxr".contains(event) else { continue }
                let query = FuzzyMatcher.Query(field)
                let candidates = narrowing.rows(for: query, count: rows.count)
                if !candidates.allSatisfy(rows.indices.contains) { return "stale row index" }
                matches = candidates.filter { FuzzyMatcher.mayMatch(query, rows[$0]) }
                narrowing.keep(matches, for: query)
                let full = rows.indices.filter { FuzzyMatcher.score(query, rows[$0]) != nil }
                if full != matches { return "narrowing lost a result" }
                let normalized = FuzzyMatcher.Query(query.key)
                for i in matches {
                    let score = LauncherRank.score(query, names: rows[i...i])
                    if score != LauncherRank.score(normalized, names: rows[i...i]) {
                        return "ranking depends on spelling"
                    }
                }
                if let target = actionsFor, !matches.contains(where: { rows[$0].text == target }) {
                    actionsFor = nil
                    actionFilter = ""
                }
                let tab = LauncherTab.of(inMode: back != nil, own: nil, hasRow: !matches.isEmpty, typed: !field.isEmpty, canAsk: true)
                if back != nil && tab == .ask { return "mode filter sent to Ask" }
                let hints = LauncherFooter.hints(main: matches.isEmpty ? nil : "Run", tab: tab)
                if hints.contains(where: { $0.key == "⌘K" }) == matches.isEmpty { return "orphan actions hint" }
            }
            return nil
        }
    }
}
