@testable import SkilliCore
import XCTest

final class ImportPlanTests: XCTestCase {
    private typealias F = ImportFixtures
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func plan(snippets: [ImportContents.SnippetItem] = [], links: [ImportContents.LinkItem] = [], copies: [ImportContents.CopyItem] = [],
                      into existing: ImportPlan.Existing = .init(), picture: (String) -> ImportPlan.PictureFile = { _ in .missing }) -> ImportPlan {
        ImportPlan(ImportContents(source: .raycast, snippets: snippets, links: links, copies: copies), into: existing, now: now, picture: picture)
    }

    private func text(_ words: String, pinned: Bool = false, age: TimeInterval = 60) -> ImportContents.CopyItem {
        .init(title: words, content: .text(words), copiedAt: now.addingTimeInterval(-age), pinned: pinned)
    }

    func testAWholeRaycastExport() throws {
        let contents = try ImportFile.read(F.container(F.export, encrypted: true), name: "Raycast.rayconfig", passphrase: F.passphrase)
        let plan = ImportPlan(contents, into: .init(snippets: [Snippet(id: "order", name: "Order", text: "Another")]))
        XCTAssertEqual(plan.snippets, [Snippet(id: "", name: "Signature", keyword: ";sig", text: "Best,\nMargot Martin"), Snippet(id: "", name: "Order", text: "Order {uuid}")])
        XCTAssertEqual(plan.quicklinks.map(\.url), ["https://example.com/search?q={query}"])
        XCTAssertEqual(plan.copies.map(\.content), [.text("Bonjour Camille")])
        XCTAssertTrue(plan.copies[0].pinned)
        XCTAssertEqual(plan.skipped, [.init(kind: .quicklink, name: "Notes", reason: .notWeb)])
        XCTAssertEqual(plan.notes, [.sameName("Order"), .placeholders(name: "Order", tokens: ["{uuid}"])])
        XCTAssertEqual(plan.summary, "2 snippets, 1 quicklink and 1 copy")
    }

    func testSnippetsThatStayOut() {
        let existing = ImportPlan.Existing(snippets: [Snippet(id: "a", name: "Address", keyword: ";addr", text: "12 rue des Lilas")])
        let plan = plan(snippets: [
            .init(name: "Address", keyword: ";addr", text: "12 rue des Lilas"),
            .init(name: "Home", keyword: ";addr", text: "12 rue des Lilas"),
            .init(name: "Office", keyword: ";addr", text: "1 place de la Paix"),
            .init(name: "First", keyword: ";so", text: "Best"),
            .init(name: "Second", keyword: ";so", text: "Cheers"),
            .init(name: "Spaces", keyword: " omw ", text: "On my way"),
            .init(name: "One", keyword: "z", text: "Z"),
            .init(name: "Long", keyword: String(repeating: "k", count: 41), text: "K"),
            .init(name: "Empty", keyword: ";e1", text: ""),
            .init(name: "Bell", keyword: ";b1", text: "a\u{1B}[31m"),
            .init(name: "Windows", keyword: ";w1", text: "a\r\nb"),
            .init(name: "Quiet", keyword: "q u", text: "Shh", expands: false)
        ], into: existing)
        XCTAssertEqual(plan.snippets.map(\.name), ["First", "Windows", "Quiet"])
        XCTAssertEqual(plan.snippets[1].text, "a\nb")
        XCTAssertEqual(plan.snippets[2].keyword, "", "Alfred did not expand it: skil.li does not either")
        XCTAssertEqual(plan.notes, [.keywordLeftOff(name: "Quiet", keyword: "q u")])
        XCTAssertEqual(plan.skipped.map(\.reason), [.alreadyHere, .alreadyHere, .keywordTaken, .keywordTaken, .keywordHasSpaces, .keywordTooShort,
                                                    .keywordTooLong, .empty, .controlCharacters])
        XCTAssertEqual(plan.groups.first, .init(kind: .snippet, reason: .alreadyHere, names: ["Address", "Home"]))
        XCTAssertEqual(plan.groups[1], .init(kind: .snippet, reason: .keywordTaken, names: ["Office", "Second"]))
        XCTAssertEqual(plan.groups.count, 7)
    }

    /// Espanso's several triggers for one text: each its own snippet, and
    /// nothing the second time.
    func testEveryTriggerOfAMatchComesIn() throws {
        let file = Data("matches:\n  - triggers: [\":hi\", \":hello\", \":hey\"]\n    replace: Hello {uuid}\n".utf8)
        let contents = try ImportFile.read(file, name: "base.yml")
        let plan = ImportPlan(contents, into: .init())
        XCTAssertEqual(plan.snippets.map(\.keyword), [":hi", ":hello", ":hey"])
        XCTAssertEqual(plan.skipped, [])
        XCTAssertEqual(plan.notes, [.placeholders(name: "Hello {uuid}", tokens: ["{uuid}"])], "said once")
        XCTAssertTrue(ImportPlan(contents, into: .init(snippets: plan.snippets)).isEmpty)
        // One removed since comes back alone.
        XCTAssertEqual(ImportPlan(contents, into: .init(snippets: [plan.snippets[0], plan.snippets[2]])).snippets.map(\.keyword), [":hello"])
        // The same one twice in a file is one.
        XCTAssertEqual(self.plan(snippets: [.init(name: "A", keyword: ";a1", text: "a"), .init(name: "A", keyword: ";a1", text: "a"),
                                            .init(name: "B", keyword: "", text: "b"), .init(name: "B", keyword: "", text: "b")]).snippets.count, 2)
    }

    /// What is written comes back the same from its file.
    func testSnippetsSurviveTheirFile() {
        let plan = plan(snippets: [.init(name: ImportText.name("A\nkeyword: ;x", or: ""), keyword: ";k#", text: "---\nname: no\n\n"),
                                   .init(name: "“Q”: \"x\"", keyword: "\"q", text: "t")])
        XCTAssertEqual(plan.snippets.count, 2)
        for snippet in plan.snippets { XCTAssertEqual(Snippet(id: "", parsing: snippet.file), snippet) }
    }

    func testQuicklinksThatStayOut() {
        let plan = plan(links: [
            .init(name: "Google", link: "https://www.google.com/search?q={argument name=\"what\"}"),
            .init(name: "npm", link: "https://www.npmjs.com/search?q={Query}"),
            .init(name: "npm again", link: "https://www.npmjs.com/search?q={query}"),
            .init(name: "App", link: "raycast://extensions"),
            .init(name: "Script", link: "javascript:alert(1)"),
            .init(name: "Clip", link: "https://example.com/?q={clipboard}"),
            .init(name: "Two", link: "https://example.com/{argument name=\"a\"}/{argument name=\"b\"}"),
            .init(name: "Empty", link: "https://")
        ], into: .init(quicklinks: Quicklink.defaults))
        XCTAssertEqual(plan.quicklinks.map(\.name), ["npm"])
        XCTAssertEqual(plan.quicklinks[0].keyword, "")
        XCTAssertEqual(plan.skipped.map(\.reason), [.alreadyHere, .alreadyHere, .notWeb, .notWeb, .placeholders(["{clipboard}"]),
                                                    .placeholders(["{argument name=\"a\"}", "{argument name=\"b\"}"]), .badAddress])
    }

    func testCopies() {
        let here = ImportPlan.hash("text", Data("Already copied".utf8))
        let files: [String: ImportPlan.PictureFile] = ["/p/a.png": .data(F.png), "/p/fake.png": .data(Data("not a picture, whatever its name".utf8)),
                                                       "/p/far.png": .elsewhere, "/p/big.png": .tooLarge]
        func shot(_ path: String) -> ImportContents.CopyItem { .init(title: path, content: .pictureFile(path), ocr: "Total") }
        let plan = plan(copies: [
            text("Already copied", pinned: true), text("New"), text("New"), text("Old", age: 90 * 86_400), text("Old and pinned", pinned: true, age: 90 * 86_400),
            text("sk-proj-" + String(repeating: "aB3dE5fG7h", count: 5)), text("a\0b"), text(" \n"), text("From tomorrow", age: -86_400),
            shot("/p/a.png"), .init(title: "again", content: .picture(F.png)), shot("/p/gone.png"), shot("/p/fake.png"), shot("/p/far.png"), shot("/p/big.png"),
            .init(title: "f", content: .files), .init(title: "o", content: .otherPicture), .init(title: "n", content: .nothing)
        ], into: .init(copies: [here], historyStarts: now.addingTimeInterval(-30 * 86_400)), picture: { files[$0] ?? .missing })
        XCTAssertEqual(plan.copies.map(\.content), [.text("New"), .text("Old and pinned"), .text("From tomorrow"), .pictureFile("/p/a.png", size: "1×1")])
        XCTAssertEqual(plan.copies.map(\.pinned), [false, true, false, false])
        XCTAssertEqual(plan.copies[2].copiedAt, now, "never in the future")
        XCTAssertEqual(plan.copies[3].ocr, "Total")
        XCTAssertEqual(plan.skipped.map(\.reason), [.alreadyHere, .alreadyHere, .tooOld, .secret, .controlCharacters, .empty, .alreadyHere, .pictureMissing,
                                                    .pictureNotPNG, .pictureElsewhere, .tooLarge, .copiedFiles, .pictureNotPNG, .empty])
        XCTAssertEqual(self.plan(copies: [text("x")], into: .init(keepsHistory: false)).skipped.map(\.reason), [.historyOff])
    }

    /// The same file twice: nothing the second time.
    func testImportingAgainAddsNothing() throws {
        let contents = try ImportFile.read(F.container(F.export), name: "a.rayconfig")
        let first = ImportPlan(contents, into: .init(), now: now)
        let second = ImportPlan(contents, into: .init(snippets: first.snippets, quicklinks: first.quicklinks, copies: Set(first.copies.map(\.hash))), now: now)
        XCTAssertTrue(second.isEmpty)
        XCTAssertEqual(second.summary, "nothing")
        XCTAssertEqual(second.skipped.filter { $0.reason == .alreadyHere }.count, 4)
    }

    /// The user reads them: SI rule, one line, no period in a reason.
    func testReasonsReadAsOneLine() {
        let reasons: [ImportPlan.Reason] = [.alreadyHere, .empty, .unreadable, .controlCharacters, .keywordTaken, .keywordHasSpaces, .keywordTooShort,
                                            .keywordTooLong, .needs("Espanso's “vars”"), .notWeb, .badAddress, .placeholders(["{clipboard}"]), .copiedFiles,
                                            .pictureMissing, .pictureNotPNG, .pictureElsewhere, .tooLarge, .secret, .tooOld, .historyOff]
        for reason in reasons { XCTAssertFalse(reason.line.isEmpty || reason.line.hasSuffix(".") || reason.line.contains("\n"), reason.line) }
        XCTAssertEqual(Set(reasons.map(\.line)).count, reasons.count)
    }
}
