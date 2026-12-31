import AppKit
import Observation
import SkilliCore
import UniformTypeIdentifiers

/// Import from Raycast or Alfred (docs/import.md): a file another app
/// exported, read and decided on this Mac (`ImportFile`, `ImportPlan`),
/// shown whole in Settings → Backup before anything is written, then
/// written in one go and taken back in one go. Settings and the self-test
/// run the same steps.
@MainActor
@Observable
final class ImportCenter {
    /// What the sheet shows; none, no sheet.
    enum Step: Equatable {
        case reading
        /// Encrypted. `wrong`: the one typed does not open it.
        case passphrase(wrong: Bool)
        case review(ImportPlan)
        case importing
        /// Why it cannot be read or written, and what to do (rule 6).
        case failed(String)
    }

    private(set) var step: Step?
    private(set) var fileName = ""
    /// The last import, for Settings → Backup's Undo.
    private(set) var last: ImportBatch?
    /// What Undo could not do, or left in place.
    private(set) var undoLine: String?
    /// Undo is at work: once at a time.
    private(set) var isUndoing = false
    /// ⌘Z left something in place: said where the user is.
    @ObservationIgnored var onUndoLine: (String) -> Void = { _ in }

    @ObservationIgnored private let snippets: SnippetLibrary
    @ObservationIgnored private let quicklinks: QuicklinkStore
    @ObservationIgnored private let clipboard: ClipboardHistory
    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let shortcuts: ShortcutStore
    @ObservationIgnored private let deletes: UndoableDeletes
    /// The file being read, kept while its passphrase is asked for.
    @ObservationIgnored private var file: Data?
    /// Changes with each file and on Cancel: work begun before is dropped.
    @ObservationIgnored private var run = 0
    /// What the last import brought and was used since: the user's now.
    @ObservationIgnored private var usedSnippets = Set<String>()
    @ObservationIgnored private var usedQuicklinks = Set<UUID>()

    init(snippets: SnippetLibrary, quicklinks: QuicklinkStore, clipboard: ClipboardHistory, preferences: Preferences, shortcuts: ShortcutStore,
         deletes: UndoableDeletes) {
        self.snippets = snippets
        self.quicklinks = quicklinks
        self.clipboard = clipboard
        self.preferences = preferences
        self.shortcuts = shortcuts
        self.deletes = deletes
    }

    // MARK: - The file

    /// The open panel, then the sheet.
    func choose() {
        guard step != .importing, !isUndoing else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ImportFile.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.prompt = "Continue"
        panel.message = "A file exported by Raycast, Alfred, macOS's Text Replacements or Espanso, or a CSV table. You see what comes in first."
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await read(url) }
    }

    func read(_ url: URL) async {
        let asked = begin(url.lastPathComponent)
        // One byte past the limit says it is too large; no more is read.
        let data = await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: ImportFile.largest + 1)) ?? Data()
        }.value
        guard asked == run else { return }
        guard let data else {
            step = .failed("“\(fileName)” could not be opened.")
            return
        }
        file = data
        await decide(passphrase: nil)
    }

    /// The passphrase typed in the sheet: used now, kept nowhere.
    func open(passphrase: String) async {
        guard case .passphrase = step, !passphrase.isEmpty else { return }
        run += 1
        step = .reading
        await decide(passphrase: passphrase)
    }

    /// The sheet closed, whatever it showed; an import being written ends.
    func cancel() {
        guard step != .importing else { return }
        run += 1
        file = nil
        step = nil
    }

    private func begin(_ name: String) -> Int {
        run += 1
        file = nil
        fileName = name
        undoLine = nil
        step = .reading
        return run
    }

    private func decide(passphrase: String?) async {
        guard let file else { return }
        let asked = run
        let name = fileName
        let existing = ImportPlan.Existing(snippets: snippets.all, quicklinks: quicklinks.links,
                                           keepsHistory: preferences.clipboardHistory && clipboard.store != nil,
                                           historyStarts: preferences.clipboardRetention.cutoff(), keepsSecrets: !preferences.clipboardSkipSecrets)
        let store = clipboard.store
        let result = await Task.detached(priority: .userInitiated) { () -> Result<ImportPlan, any Error> in
            Result {
                let contents = try ImportFile.read(file, name: name, passphrase: passphrase)
                var now = existing
                now.copies = contents.copies.isEmpty ? [] : store?.hashes() ?? []
                return ImportPlan(contents, into: now) { ImportPicture.read($0) }
            }
        }.value
        guard asked == run else { return }
        switch result {
        case .success(let plan):
            self.file = nil
            // Never a name nor a word of it: only how many.
            Log.trace("Import: \(plan.source.title), \(plan.summary) ready, \(plan.skipped.count) left out")
            step = .review(plan)
        case .failure(ImportFailure.passphraseNeeded):
            step = .passphrase(wrong: false)
        case .failure(ImportFailure.wrongPassphrase):
            step = .passphrase(wrong: true)
        case .failure(let error):
            self.file = nil
            step = .failed(error.localizedDescription)
        }
    }

    // MARK: - Writing

    private var writer: ImportWriter { ImportWriter(snippets: snippets, quicklinks: quicklinks, store: clipboard.store) }

    /// The sheet's Import: everything it showed, or nothing. What fails
    /// takes back what was written before it; what could not be is the
    /// last import, for Undo to try again.
    func importNow() async {
        guard case .review(let plan) = step, !plan.isEmpty, !isUndoing else { return }
        step = .importing
        do {
            let batch = try await writer.write(plan) { path in
                guard case .data(let data) = ImportPicture.read(path) else { return nil }
                return data
            }
            remember(batch)
            Log.trace("Import: \(batch.summary) from \(batch.source)")
            // Offered while the sheet has the keys: the window it is over
            // takes it, its strip in sight once the sheet goes.
            deletes.imported(batch.summary, from: batch.source) { [weak self] in
                Task { await self?.undoOffered(batch.date) }
            }
            step = nil
        } catch {
            Log.actions.error("Import: \(error.localizedDescription, privacy: .public)")
            if let stopped = error as? ImportWriter.Stopped, !stopped.left.isEmpty { remember(stopped.left) }
            clipboard.importChanged()
            Self.changed()
            step = .failed(error.localizedDescription)
        }
    }

    private func remember(_ batch: ImportBatch) {
        last = batch
        usedSnippets = []
        usedQuicklinks = []
        if !batch.copies.isEmpty { clipboard.importChanged() }
        Self.changed()
    }

    // MARK: - Undo

    /// A snippet typed or copied, by any path (`SnippetExpander.onUse`).
    func used(snippet id: String) {
        if last != nil { usedSnippets.insert(id) }
    }

    /// A quicklink opened, by any path, or its address copied.
    func used(quicklink id: UUID) {
        if last != nil { usedQuicklinks.insert(id) }
    }

    /// ⌘Z, or the strip's Undo. Taken back by the pane's own Undo
    /// meanwhile: nothing left to do.
    private func undoOffered(_ date: Date) async {
        guard last?.date == date else { return }
        await undoLast()
        if let undoLine { onUndoLine(undoLine) }
    }

    /// The last import gone, but for what the user changed or used since,
    /// or gave a shortcut, an alias or a pin: none of these is touched.
    /// What could not be removed stays the last import, to try again.
    func undoLast() async {
        guard let batch = last, !isUndoing, step != .importing else { return }
        isUndoing = true
        defer { isUndoing = false }
        undoLine = nil
        let named = Set(preferences.launcherAliases.map(\.id)).union(preferences.launcherPins)
        let actions = Set(shortcuts.config.shortcuts.map(\.action.id))
        let snippetsInUse = batch.snippets.filter { snippet in
            usedSnippets.contains(snippet.id) || named.contains(LauncherItem.snippet(snippet).learningID) || actions.contains(SkilliAction.snippet(snippet.id).id)
        }.map(\.id)
        let quicklinksInUse = batch.quicklinks.filter { link in
            usedQuicklinks.contains(link.id) || named.contains(LauncherItem.quicklink(link, query: "").learningID)
                || actions.contains(SkilliAction.quicklink(link.id).id)
        }.map(\.id)
        let back = await writer.takeBack(batch, snippetsInUse: Set(snippetsInUse), quicklinksInUse: Set(quicklinksInUse))
        last = back.left.isEmpty ? nil : back.left
        clipboard.importChanged(gone: back.goneCopies)
        Self.changed()
        Log.trace("Import: taken back, \(back.kept ?? "nothing") kept, \(back.left.summary) left")
        var lines: [String] = []
        if let problem = back.problem { lines.append("Could not be taken back: \(back.left.summary). \(problem) Undo tries again.") }
        if let kept = back.kept { lines.append("Kept, changed or used since: \(kept).") }
        if !lines.isEmpty { undoLine = lines.joined(separator: " ") }
    }

    /// Settings' lists that keep their own copy read again.
    private static func changed() {
        NotificationCenter.default.post(name: SettingTools.changed, object: nil)
    }
}
