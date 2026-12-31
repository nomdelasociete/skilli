import XCTest
@testable import SkilliCore

final class MarkdownBlocksTests: XCTestCase {
    func testBlocks() {
        let text = """
        ## Two tasks
        Deux tâches en cours :

        - **SAFR-123** « Développer le lot 3 »
          - sub point
        1. first
        12) twelfth
        > a quote
        ```swift
        let x = 1
        ```
        ---
        #hashtag stays text
        """
        let lines = MarkdownBlocks.lines(text)
        XCTAssertEqual(lines[0], .init(.heading(level: 2), "Two tasks"))
        XCTAssertEqual(lines[1], .init(.paragraph, "Deux tâches en cours :"))
        XCTAssertEqual(lines[2], .init(.blank, ""))
        XCTAssertEqual(lines[3], .init(.bullet(depth: 0), "**SAFR-123** « Développer le lot 3 »"))
        XCTAssertEqual(lines[4], .init(.bullet(depth: 1), "sub point"))
        XCTAssertEqual(lines[5], .init(.numbered(marker: "1.", depth: 0), "first"))
        XCTAssertEqual(lines[6], .init(.numbered(marker: "12)", depth: 0), "twelfth"))
        XCTAssertEqual(lines[7], .init(.quote, "a quote"))
        XCTAssertEqual(lines[8], .init(.code, "let x = 1", fence: .init(number: 0, language: "swift")))
        XCTAssertEqual(lines[9], .init(.rule, ""))
        XCTAssertEqual(lines[10], .init(.paragraph, "#hashtag stays text"))
    }

    func testFencesSayTheirLanguageAndStayApart() {
        let text = "```ts title=\"a.ts\"\nlet a\n\nlet b\n```\n~~~ python\nx\n~~~\n```\nplain\n```\n```{.rust}\ny\n```"
        let code = MarkdownBlocks.lines(text).filter { $0.kind == .code }
        XCTAssertEqual(code.map(\.text), ["let a", "", "let b", "x", "plain", "y"])
        XCTAssertEqual(code.map(\.fence?.number), [0, 0, 0, 1, 2, 3])
        XCTAssertEqual(code.map(\.fence?.language), ["ts", "ts", "ts", "python", nil, "rust"])
    }

    /// The lines of code, each after its fence's number.
    private func code(_ text: String) -> [String] {
        MarkdownBlocks.lines(text).filter { $0.kind == .code }.map { "\($0.fence?.number ?? -1):\($0.text)" }
    }

    func testAFenceClosesOnItsOwnMarks() {
        // Four hold an example of three.
        let nested = "````markdown\n```swift\nlet a\n```\n````\nafter"
        XCTAssertEqual(code(nested), ["0:```swift", "0:let a", "0:```"])
        XCTAssertEqual(MarkdownBlocks.lines(nested).last, .init(.paragraph, "after"))
        // The other mark, fewer, or a word after them close nothing.
        XCTAssertEqual(code("```\n~~~\na\n```\nb"), ["0:~~~", "0:a"])
        XCTAssertEqual(code("~~~\n```\na\n~~~\nb"), ["0:```", "0:a"])
        XCTAssertEqual(code("~~~~\n~~~\n~~~~\nb"), ["0:~~~"])
        XCTAssertEqual(code("```\n```js\na\n```\nb"), ["0:```js", "0:a"])
        // More, and spaces after, do.
        XCTAssertEqual(code("```\na\n`````  \nb"), ["0:a"])
        XCTAssertEqual(code("  ```\n  a\n  ```\t\nb"), ["0:  a"])
        // Never closed (an answer still being written): to the end.
        XCTAssertEqual(code("a\n```swift\nlet a\n\n~~~"), ["0:let a", "0:", "0:~~~"])
        // Code inside a line opens nothing.
        XCTAssertEqual(MarkdownBlocks.lines("```a```\nb").map(\.kind), [.paragraph, .paragraph])
    }

    func testPlainKeepsTheBlankLinesOfCode() {
        let plain = { MarkdownBlocks.plain($0) { $0 } }
        XCTAssertEqual(plain("a\n\n\n\nb\n```\nlet a\n\n\n\nlet b\n\n\n```\n\n\nc"), "a\n\nb\nlet a\n\n\n\nlet b\n\n\n\nc")
        XCTAssertEqual(plain("a\n\n---\n\nb"), "a\n\nb")
    }

    func testPlainAndDetection() {
        let strip: (String) -> String = { $0.replacingOccurrences(of: "**", with: "") }
        XCTAssertEqual(MarkdownBlocks.plain("## Title\n- **a** b\n2. c", plainInline: strip), "Title\n• a b\n2. c")
        XCTAssertTrue(MarkdownBlocks.looksLikeMarkdown("Deux tâches : **SAFR-123**"))
        XCTAssertTrue(MarkdownBlocks.looksLikeMarkdown("- one\n- two"))
        XCTAssertFalse(MarkdownBlocks.looksLikeMarkdown("C'est une salutation. Rien d'autre - vraiment."))
        XCTAssertFalse(MarkdownBlocks.looksLikeMarkdown("Il est 14 h 05."))
    }
}
