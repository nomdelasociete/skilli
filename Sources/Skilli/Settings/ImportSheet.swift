import SkilliCore
import SwiftUI

/// Settings → Backup's Import from Raycast or Alfred…: the button, the
/// last import with its Undo, and the sheet that shows what comes in.
struct ImportSection: View {
    let importer: ImportCenter

    var body: some View {
        Section {
            HStack {
                Button("Import from Raycast or Alfred…") { importer.choose() }
                    .disabled(importer.isUndoing)
                Spacer()
                if let line = importer.undoLine {
                    Text(line)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .settingAnchor("section.importFromApps")
            if let last = importer.last {
                LabeledContent {
                    Button(importer.isUndoing ? "Undoing…" : "Undo") { Task { await importer.undoLast() } }
                        .disabled(importer.isUndoing)
                } label: {
                    Text("Last import")
                    Text("\(last.summary) from \(last.source), \(last.date.formatted(date: .omitted, time: .shortened))")
                }
            }
        } footer: {
            Text("Snippets, quicklinks and clipboard history from a Raycast export (.rayconfig, encrypted or not, or JSON); snippets from an Alfred collection, macOS's text replacements, Espanso or a CSV table. You see what comes in before anything is written, and nothing you have is replaced. The file is read on this Mac.")
        }
        .sheet(isPresented: Binding(get: { importer.step != nil }, set: { if !$0 { importer.cancel() } })) {
            ImportSheet(importer: importer)
        }
        // Another pane shown (a link, an agent): not waiting there for later.
        .onDisappear { importer.cancel() }
    }
}

/// The file's passphrase when it has one, then what comes in, what stays
/// out and why; Import writes it all, Cancel nothing.
private struct ImportSheet: View {
    let importer: ImportCenter
    @State private var passphrase = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch importer.step {
            case .passphrase(let wrong): unlock(wrong: wrong)
            case .review(let plan): review(plan)
            case .failed(let why): failed(why)
            case .importing: working("Importing…")
            case .reading, nil: working("Reading “\(importer.fileName)”…")
            }
        }
        .frame(width: 560)
        .interactiveDismissDisabled(importer.step == .importing)
    }

    private func header(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private func buttons(cancel: String, @ViewBuilder _ action: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Spacer()
                Button(cancel) { importer.cancel() }
                    .keyboardShortcut(.cancelAction)
                action()
            }
            .padding(14)
        }
    }

    private func working(_ words: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(words).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    // MARK: - Encrypted

    @ViewBuilder
    private func unlock(wrong: Bool) -> some View {
        header("Unlock “\(importer.fileName)”", "Type the passphrase set in Raycast when it was exported. It is used once, on this Mac, and never kept.")
        VStack(alignment: .leading, spacing: 6) {
            SecureField("Passphrase", text: $passphrase)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .onSubmit(open)
            if wrong {
                Text(ImportFailure.wrongPassphrase.localizedDescription)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .onAppear { typing = true }
        buttons(cancel: "Cancel") {
            Button("Open", action: open)
                .keyboardShortcut(.defaultAction)
                .disabled(passphrase.isEmpty)
        }
    }

    private func open() {
        let typed = passphrase
        passphrase = ""
        Task { await importer.open(passphrase: typed) }
    }

    // MARK: - What comes in

    @ViewBuilder
    private func review(_ plan: ImportPlan) -> some View {
        header(plan.isEmpty ? "Nothing to Import" : "Import \(plan.summary)?",
               plan.isEmpty ? "From \(plan.source.title). Everything in “\(importer.fileName)” stays out, for the reasons below."
                   : "From \(plan.source.title). Nothing you have in skil.li is changed or replaced.")
        // As tall as what it says, up to a point; then it scrolls.
        ViewThatFits(in: .vertical) {
            contents(plan)
            ScrollView { contents(plan) }
        }
        .frame(maxHeight: 420)
        buttons(cancel: plan.isEmpty ? "Close" : "Cancel") {
            if !plan.isEmpty {
                Button("Import") { Task { await importer.importNow() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func contents(_ plan: ImportPlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !plan.snippets.isEmpty {
                part(ImportPlan.Kind.snippet.counted(plan.snippets.count), plan.snippets.map { snippet in
                    Line(name: snippet.name, detail: snippet.keyword)
                })
            }
            if !plan.quicklinks.isEmpty {
                part(ImportPlan.Kind.quicklink.counted(plan.quicklinks.count), plan.quicklinks.map { link in
                    Line(name: link.name, detail: link.url)
                })
            }
            if !plan.copies.isEmpty { part(copiesTitle(plan.copies), []) }
            if !plan.notes.isEmpty {
                part("Good to know", plan.notes.map { Line(name: $0.line, detail: "") })
            }
            if plan.source == .textReplacements, !plan.snippets.isEmpty {
                note("macOS still expands its own: remove them in System Settings → Keyboard → Text Replacements, or both answer.")
            }
            if !plan.groups.isEmpty {
                part("Left out", plan.groups.map { group in
                    Line(name: "\(group.kind.counted(group.names.count)): \(group.reason.line)", detail: "", under: Self.few(group.names))
                })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
    }

    private struct Line {
        let name: String
        let detail: String
        var under = ""
    }

    /// The most lines a part shows: a file may hold thousands.
    private static let mostLines = 40

    private func part(_ title: String, _ lines: [Line]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            ForEach(Array(lines.prefix(Self.mostLines).enumerated()), id: \.offset) { _, line in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(line.name)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Text(line.detail)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if !line.under.isEmpty {
                        Text(line.under)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            if lines.count > Self.mostLines {
                Text("and \(lines.count - Self.mostLines) more").foregroundStyle(.secondary)
            }
        }
    }

    private func note(_ words: String) -> some View {
        Text(words)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "40 copies: 3 pinned, 2 pictures".
    private func copiesTitle(_ copies: [ImportPlan.Copy]) -> String {
        let pinned = copies.filter(\.pinned).count
        let pictures = copies.filter { if case .text = $0.content { false } else { true } }.count
        let more = [pinned > 0 ? "\(pinned) pinned" : nil, pictures > 0 ? "\(pictures) picture\(pictures == 1 ? "" : "s")" : nil].compactMap(\.self)
        return ImportPlan.Kind.copy.counted(copies.count) + " for the clipboard history" + (more.isEmpty ? "" : ": " + more.joined(separator: ", "))
    }

    /// "Sign-off, Address, Phone and 4 more".
    private static func few(_ names: [String]) -> String {
        let shown = names.prefix(5).map { UndoDelete.shortened($0, limit: 40) }.joined(separator: ", ")
        return names.count > 5 ? "\(shown) and \(names.count - 5) more" : shown
    }

    // MARK: - Not read

    @ViewBuilder
    private func failed(_ why: String) -> some View {
        header("Not Imported", why)
        buttons(cancel: "Close") {
            Button("Choose Another File…") {
                importer.cancel()
                // Once the sheet is gone: the panel is modal.
                DispatchQueue.main.async { importer.choose() }
            }
        }
    }
}
