import Foundation
import SkilliCore

extension Simulation {
    static func clipboard(in folder: URL) throws -> Simulation {
        // ClipboardSupport links the app's SQLite store and its logger into
        // this test target. No pasteboard, user data or app process.
        let store = try ClipboardStore(folder: folder, inMemory: true)
        return Simulation(name: "clipboard", alphabet: "aablckxpfdsznntTj", probes: [
            ("recopy a pin and undo under a filter", "aplalfdpfz"),
            ("undo after row id reuse", "apdblz"),
            ("repin a fresh copy without doubling it", "apdaz"),
            ("selection across filters then delete during paste", "lasfsfjdn"),
            ("sequence expiry, exhaustion and external copy", "abntnTnnnankn"),
            ("transient copy, token and transformed link", "xklc")
        ]) { trace in
            for row in store.search("") { try store.delete(row.id) }
            var history: [ClipboardStore.Item] = [] // newest first, independent of pin order
            var undo: ClipboardStore.Forgotten?
            var links = false
            var selected: Set<Int64> = []
            var sequence = PasteSequence()
            var changes = 0
            var now = Date(timeIntervalSince1970: 0)
            var remaining: ArraySlice<Int64> = []
            var deadline: Date?
            var chosen = false
            let link = "https://example.com/a?id=7&utm_source=test"
            let token = "ghp_" + String(repeating: "x", count: 36)

            for event in trace {
                now.addTimeInterval(1)
                let visible = history.filter { !links || $0.text == link }
                switch event {
                case "a", "b", "l", "c", "k", "x":
                    changes += 1
                    deadline = nil
                    let text: String = switch event {
                    case "a": "  Blue\nsky  "
                    case "b": "Green tea"
                    case "l": link
                    case "c": "#3E8E7E"
                    case "k": token
                    default: "Transient"
                    }
                    var types = ["public.text"]
                    if event == "x" { types.append("org.nspasteboard.TransientType") }
                    let allowed = ClipboardPolicy.shouldRecord(types: types, app: nil, excluded: [])
                    if allowed == (event == "x") { return "transient copy" }
                    if !allowed { continue }
                    if (ClipboardSecret.name(of: text) != nil) != (event == "k") { return "token filtering" }
                    if event == "k" {
                        let sentence = "Copied " + text
                        if ClipboardSecret.held(in: sentence) == nil || ClipboardMeaning.excerpt(sentence).contains(text) {
                            return "embedded token exposed"
                        }
                        continue
                    }
                    let new = ClipboardStore.NewItem(kind: .text, text: text, hash: text)
                    let (item, inserted) = try store.add(new, at: now)
                    let old = history.first { $0.text == text }
                    if inserted != (old == nil) || item.copies != (old?.copies ?? 0) + 1 ||
                        item.pinnedAt != old?.pinnedAt || item.copiedAt != now { return "recopy metadata" }
                    if let old, old.id != item.id { return "recopy identity" }
                    history.removeAll { $0.text == text }
                    history.insert(item, at: 0)
                    let results = ClipboardTransform.all(for: item.text).map(\.text)
                    if results.isEmpty || results.contains(text) || Set(results).count != results.count { return "paste transforms" }
                    if text == link, !results.contains("https://example.com/a?id=7") { return "tracking removal" }
                case "p":
                    if let row = visible.first, let i = history.firstIndex(of: row) {
                        history[i].pinnedAt = row.isPinned ? nil : now
                        if try store.setPinned(!row.isPinned, for: row.id, at: now) != history[i] { return "pin metadata" }
                    }
                case "f": links.toggle()
                case "s":
                    if let row = visible.first {
                        if !selected.insert(row.id).inserted { selected.remove(row.id) }
                    }
                case "d":
                    if let row = visible.first {
                        undo = try store.forget(row.id)
                        if undo?.item != row { return "forgot wrong row" }
                        selected.remove(row.id)
                        history.removeAll { $0.id == row.id }
                    }
                case "z":
                    guard let saved = undo else { continue }
                    undo = nil
                    let old = saved.item
                    let restored = try store.restore(saved)
                    if let i = history.firstIndex(where: { $0.text == old.text }) {
                        if !history[i].isPinned { history[i].pinnedAt = old.pinnedAt }
                        if restored != history[i] { return "undo after recopy" }
                    } else {
                        if !history.contains(where: { $0.id == old.id }), restored != old { return "undo not exact" }
                        if restored.text != old.text || restored.pinnedAt != old.pinnedAt ||
                            restored.copies != old.copies || restored.copiedAt != old.copiedAt { return "undo after id reuse" }
                        history.append(restored)
                        history.sort { $0.copiedAt > $1.copiedAt }
                    }
                case "t": now.addTimeInterval(28) // next key at exactly 30 seconds
                case "T": now.addTimeInterval(31)
                default: // j begins a selection, n pastes the next snapshot entry
                    let pasted: Int64?
                    if event == "j" {
                        let rows = history.filter { selected.contains($0.id) }.reversed()
                        let copies = store.items(selected.sorted()).map {
                            ClipboardSelection.Copy(id: $0.id, copied: $0.copiedAt, family: .text, text: $0.text)
                        }
                        let joined = rows.map(\.text).joined(separator: "\n")
                        if ClipboardSelection.paste(copies) != (rows.isEmpty ? .none : .text(joined)) { return "joined selection" }
                        remaining = rows.map(\.id)[...]
                        chosen = true
                        pasted = sequence.begin(with: ClipboardSelection.ordered(copies).map(\.id), now: now)
                    } else {
                        if now > (deadline ?? .distantPast) {
                            remaining = history.map(\.id)[...]
                            chosen = false
                        }
                        pasted = sequence.next(now: now, changeCount: changes) { store.search("").map(\.id) }
                    }
                    if pasted != remaining.popFirst() || chosen != sequence.chosen { return "paste order or restart" }
                    deadline = nil
                    if pasted != nil {
                        changes += 1
                        sequence.wrote(changeCount: changes)
                        deadline = now.addingTimeInterval(30)
                    }
                }
                guard "ablcpfdz".contains(event) else { continue }
                let pins = history.filter(\.isPinned).sorted { $0.pinnedAt! < $1.pinnedAt! }
                if store.pinned() != pins { return "pin order" }
                if store.search("", only: links ? .kind(.link) : nil) != history.filter({ !links || $0.text == link }) {
                    return "filtered history"
                }
                if !selected.isSubset(of: history.map(\.id)) { return "orphan selection" }
            }
            return nil
        }
    }
}
