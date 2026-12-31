import XCTest
@testable import SkilliCore

final class SyntaxHighlightTests: XCTestCase {
    private typealias Kind = SyntaxHighlight.Kind

    /// Each span as "kind:text".
    private func read(_ code: String, _ language: String? = nil) -> [String] {
        let text = code as NSString
        return SyntaxHighlight.spans(in: code, language: language).map { "\($0.kind):\(text.substring(with: $0.nsRange))" }
    }

    /// The same without the marks.
    private func words(_ code: String, _ language: String? = nil) -> [String] {
        read(code, language).filter { !$0.hasPrefix("punctuation:") }
    }

    private func dialect(_ code: String, _ language: String? = nil) -> SyntaxHighlight.Dialect? {
        SyntaxHighlight.Lexer(code, language: language).dialect
    }

    /// In order, none over another, none empty, all inside the text.
    private func assertWellFormed(_ spans: [SyntaxHighlight.Span], length: Int, _ note: String = "", file: StaticString = #filePath, line: UInt = #line) {
        var end = 0
        for span in spans {
            XCTAssertGreaterThanOrEqual(span.range.lowerBound, end, note, file: file, line: line)
            XCTAssertFalse(span.range.isEmpty, note, file: file, line: line)
            XCTAssertNotEqual(span.kind, .plain, note, file: file, line: line)
            end = span.range.upperBound
        }
        XCTAssertLessThanOrEqual(end, length, note, file: file, line: line)
    }

    // MARK: - Languages

    func testSwift() {
        XCTAssertEqual(read("let name: String = \"Camille\" // who", "Swift"), [
            "keyword:let", "punctuation::", "type:String", "punctuation:=", "string:\"Camille\"", "comment:// who"
        ])
        XCTAssertEqual(words("@MainActor func add(_ a: Int, to b: Int) -> T { return a + 0xFF }", "swift"), [
            "keyword:@MainActor", "keyword:func", "type:Int", "type:Int", "type:T", "keyword:return", "number:0xFF"
        ])
        XCTAssertEqual(words("#if DEBUG\nshow(text, limit: 4_000)\n#endif", "swift"), ["keyword:#if", "key:limit", "number:4_000", "keyword:#endif"])
        XCTAssertEqual(words("/* a /* b */ c */ let x", "swift"), ["comment:/* a /* b */ c */", "keyword:let"])
        XCTAssertEqual(words("let a = \"\"\"\nsay \"hi\"\n\"\"\"\nlet b", "swift"), ["keyword:let", "string:\"\"\"\nsay \"hi\"\n\"\"\"", "keyword:let"])
        XCTAssertEqual(words(##"let a = #"C:\"d"# + "e""##, "swift"), ["keyword:let", ##"string:#"C:\"d"#"##, "string:\"e\""])
        XCTAssertEqual(words(#"p("a \(f("b")) c") + x"#, "swift"), [#"string:"a \(f("b")) c""#])
    }

    func testOtherLanguages() {
        XCTAssertEqual(words("fn f<'a>(x: &'a str) -> char { 'b' }", "rust"), ["keyword:fn", "key:x", "type:str", "type:char", "string:'b'"])
        XCTAssertEqual(words(##"let mut s = r#"a "b" c"#;"##, "rs"), ["keyword:let", "keyword:mut", ##"string:r#"a "b" c"#"##])
        XCTAssertEqual(words("const a = { b: `c ${d(`e`)} f`, 'g': 1 };", "ts"), ["keyword:const", "key:b", "string:`c ${d(`e`)} f`", "key:'g'", "number:1"])
        XCTAssertEqual(words("def f(x):  # note\n    return x // 2", "python"), ["keyword:def", "comment:# note", "keyword:return", "number:2"])
        XCTAssertEqual(words("f'{a}' + rb\"\\d\" + '''x\ny'''", "py"), ["string:f'{a}'", "string:rb\"\\d\"", "string:'''x\ny'''"])
        XCTAssertEqual(words("#include <stdio.h>\nint main(void) { char c = '\\n'; }", "C"),
                       ["keyword:#include", "type:int", "keyword:void", "type:char", "string:'\\n'"])
        XCTAssertEqual(words("func (s *Server) Run() error { return nil }", "go"), ["keyword:func", "type:Server", "type:Run", "type:error", "keyword:return", "keyword:nil"])
        XCTAssertEqual(words("a:hover { font-size: 12px; background: url(https://example.com/a.png); }", "CSS"),
                       ["key:font-size", "number:12px", "key:background"])
        XCTAssertEqual(words("on:\n  runs-on: linux # why\n  - name: don't\n  url: https://example.com", "yaml"),
                       ["key:on", "key:runs-on", "comment:# why", "key:name", "key:url"])
        XCTAssertEqual(words("[a]\nname = \"b\"", "toml"), ["key:name", "string:\"b\""])
    }

    func testJSON() {
        XCTAssertEqual(read("{\"a\": [1, -2.5e+3, true], \"b\" : \"c\"}", "JSON"), [
            "punctuation:{", "key:\"a\"", "punctuation::", "punctuation:[", "number:1", "punctuation:,", "number:-2.5e+3", "punctuation:,",
            "keyword:true", "punctuation:],", "key:\"b\"", "punctuation::", "string:\"c\"", "punctuation:}"
        ])
        XCTAssertEqual(words("{\"a\\\"b\": null}", "json"), ["key:\"a\\\"b\"", "keyword:null"])
    }

    func testSQL() {
        XCTAssertEqual(words("SELECT id, count(*) FROM users WHERE name = 'O''Neil' AND age > 3 -- who", "SQL"), [
            "keyword:SELECT", "keyword:FROM", "keyword:WHERE", "string:'O'", "string:'Neil'", "keyword:AND", "number:3", "comment:-- who"
        ])
        XCTAssertEqual(words("create table `t` (a varchar(20), b timestamp default null)", "sql"), [
            "keyword:create", "keyword:table", "key:`t`", "type:varchar", "number:20", "type:timestamp", "keyword:default", "keyword:null"
        ])
        // A backslash is a character like any other.
        XCTAssertEqual(words("select 'C:\\' as x", "postgres"), ["keyword:select", "string:'C:\\'", "keyword:as"])
    }

    func testShell() {
        XCTAssertEqual(words("export A=1 # set\nif [ $A = 1 ]; then echo \"${A} it's\" --long -v; fi", "sh"), [
            "keyword:export", "key:A", "number:1", "comment:# set", "keyword:if", "key:$A", "number:1", "keyword:then", "keyword:echo",
            "string:\"${A} it's\"", "key:--long", "key:-v", "keyword:fi"
        ])
        XCTAssertEqual(words("cat ./do.txt run-for-it $# ${B:-c}", "bash"), ["key:$#", "key:${B:-c}"])
        XCTAssertEqual(words("echo 'a\\' b", "zsh"), ["keyword:echo", "string:'a\\'"])
    }

    // MARK: - Which language

    func testHints() {
        XCTAssertEqual(dialect("x", "JSON"), .json)
        XCTAssertEqual(dialect("x", " PostgreSQL "), .sql)
        for name in ["sh", "bash", "zsh", "Shell", "console"] { XCTAssertEqual(dialect("x", name), .shell, name) }
        for name in ["swift", "ts", "tsx", "Python", "rust", "C++", "objective-c", "go", "Java", "brainfuck"] { XCTAssertEqual(dialect("x", name), .generic, name) }
        // Text, or markup, whose words are prose.
        for name in ["text", "markdown", "diff", "HTML", "xml"] { XCTAssertNil(dialect("let x = 1", name), name) }
        XCTAssertEqual(read("let x = 1", "text"), [])
        // Every language the history tells apart but markup is read.
        for name in CodeLanguage.signs.keys { XCTAssertNotNil(dialect("x", name), name) }
    }

    func testToldFromTheText() {
        XCTAssertEqual(dialect("{\n  \"a\": 1\n}"), .json)
        XCTAssertEqual(dialect("[{\"a\": 1}]"), .json)
        XCTAssertEqual(dialect("[\"a\", \"b\"]"), .json)
        XCTAssertEqual(dialect("#!/bin/zsh\nls"), .shell)
        XCTAssertEqual(dialect("$ ls -la"), .shell)
        XCTAssertEqual(dialect("brew install example"), .shell)
        XCTAssertEqual(dialect("SELECT *\nFROM users"), .sql)
        XCTAssertEqual(dialect("select id from users;"), .sql)
        XCTAssertEqual(dialect("let x = 1"), .generic)
        XCTAssertEqual(dialect("if (a) { b(); }", ""), .generic)
        XCTAssertEqual(dialect("print(x)\nfor a in b:\n    a.add(1)"), .generic)
        XCTAssertEqual(dialect("total += 1"), .generic)
        XCTAssertEqual(dialect("FOO=bar"), .generic)
        XCTAssertEqual(dialect("// a note\nsome call"), .generic)
        // What the history finds to be code in no language is colored.
        let told = "call(a);\nother(b);\nif (c) {\n  d();\n}"
        XCTAssertEqual(CodeLanguage.guess(told), "")
        XCTAssertEqual(dialect(told), .generic)
        // Marks a sentence can hold.
        for prose in ["See https://example.com/search?q=a&lang=en for more.", "https://example.com/?a=b", "Hello {name}, see [this] and <that>.",
                      "Set the width = 3 if it is there.", "Open the file(s) for me (if any).", "- first; \n- then: a = b", "git is great for this.",
                      "snake_case and other_name in a list"] {
            XCTAssertNil(dialect(prose), prose)
        }
        // Prose keeps its one color.
        XCTAssertNil(dialect("Select one of these for the list, if it is there."))
        XCTAssertNil(dialect(""))
        XCTAssertNil(dialect(" \n "))
    }

    /// A grammar of their own, with no name to say so.
    func testMarkupAndDiffsWithoutANameStayPlain() {
        for text in ["<div>Hi there</div>", "<div class=\"a\">\n  <p>if</p>\n</div>", "<!DOCTYPE html>\n<html>", "<?xml version=\"1.0\"?>\n<a b=\"c\"/>",
                     "\n  <a href=\"https://example.com\">let</a>",
                     "diff --git a/a.swift b/a.swift\nindex 1..2 100644\n--- a/a.swift\n+++ b/a.swift", "--- a/a.js\n+++ b/a.js\n@@ -1 +1 @@\n-let a = 1;",
                     "+++ b/a.js\n+let a = 1;", "@@ -1,2 +1,2 @@\n-foo();\n+bar();"] {
            XCTAssertNil(dialect(text), text)
            XCTAssertEqual(read(text), [], text)
        }
    }

    // MARK: - Edges

    func testNeverClosed() {
        // A string ends with its line, the next one is read again.
        XCTAssertEqual(words("a = \"never\nlet b", "swift"), ["string:\"never", "keyword:let"])
        XCTAssertEqual(words("a = `never\nlet b", "js"), ["string:`never", "keyword:let"])
        XCTAssertEqual(words("echo \"never\nexport B=1", "sh"), ["keyword:echo", "string:\"never", "keyword:export", "key:B", "number:1"])
        XCTAssertEqual(words("select 'never\nfrom t", "sql"), ["keyword:select", "string:'never", "keyword:from"])
        // A comment over lines, or a text, goes to the end: the copy stops in it.
        XCTAssertEqual(words("x /* never\nlet b", "swift"), ["comment:/* never\nlet b"])
        XCTAssertEqual(words("x = \"\"\"never\nlet b", "swift"), ["string:\"\"\"never\nlet b"])
        for code in ["\"", "'", "`", "\\", "\"\\", "'\\", "/*", "/", "#", "#\"", "$", "${", "@", "-", "0x", "1.", "1e+", "r#", "\"\"\"\\", "\"\\("] {
            for language in [nil, "swift", "rust", "js", "json", "sql", "sh", "python", "css", "yaml", "c"] {
                let length = (code as NSString).length
                assertWellFormed(SyntaxHighlight.spans(in: code, language: language), length: length, "\(code) in \(language ?? "none")")
            }
        }
    }

    func testEscapes() {
        XCTAssertEqual(words(#"a("b \" c", "d\\") + e"#, "js"), [#"string:"b \" c""#, #"string:"d\\""#])
        XCTAssertEqual(words(#"a = 'it\'s' + b"#, "python"), [#"string:'it\'s'"#])
    }

    func testUnicode() {
        // Offsets are UTF-16: an emoji is two, a family many more.
        XCTAssertEqual(words("let été = \"👩‍👩‍👧 où ça\" // 漢字 🎉\nlet b", "swift"),
                       ["keyword:let", "string:\"👩‍👩‍👧 où ça\"", "comment:// 漢字 🎉", "keyword:let"])
        XCTAssertEqual(words("'🎉' + 'é' + x", "rust"), ["string:'🎉'", "string:'é'"])
        // An apostrophe in a word opens nothing.
        XCTAssertEqual(words("aujourd'hui = 1; l'été = 2", "js"), ["number:1", "number:2"])
        XCTAssertEqual(words("a\r\nlet b\r\n", "swift"), ["keyword:let"])
    }

    func testMarksMembersAndNumbers() {
        XCTAssertEqual(read("f({[a]});", "js"), ["punctuation:({[", "punctuation:]});"])
        XCTAssertEqual(words("a.default.in + b.class", "swift"), [])
        XCTAssertEqual(words("for i in 0..<n { x[0...in] }", "swift"), ["keyword:for", "keyword:in", "number:0", "number:0", "keyword:in"])
        XCTAssertEqual(words("1.5 + 1.max + 6.02e-23 + 3e", "swift"), ["number:1.5", "number:1", "number:6.02e-23", "number:3e"])
        XCTAssertEqual(words("MAX_SIZE = HTTPServer", "c"), ["type:HTTPServer"])
        XCTAssertEqual(words("a = https://example.com // b"), ["comment:// b"])
    }

    func testCodeInsideAString() {
        // Closed on its line or not at all; the next line is read again.
        XCTAssertEqual(words("a = \"b \\(c\nlet d = \")\"", "swift"), ["string:\"b \\(c", "keyword:let", "string:\")\""])
        XCTAssertEqual(words("a = \"\\(b) \\(c\" + 1", "swift"), ["string:\"\\(b) \\(c\"", "number:1"])
        // Over lines in a template, however long.
        let long = "`${ [\n" + String(repeating: "`a`,\n", count: 60) + "] }`"
        XCTAssertEqual(words(long + " + 1", "js"), ["string:" + long, "number:1"])
    }

    // MARK: - Pieces

    /// Read piece by piece, wherever the cuts fall, each character has the
    /// color it has read whole.
    func testPiecesReadAsTheWhole() {
        let code = """
        /* a comment
           over lines */ func go(_ x: Int) -> String {
            let t = \"\"\"
            text 🎉 over
            lines
            \"\"\"
            return "a \\(x) b" + #"raw"# // done
        }
        """
        let length = (code as NSString).length
        func kinds(_ spans: [SyntaxHighlight.Span]) -> [Kind] {
            var kinds = [Kind](repeating: .plain, count: length)
            for span in spans { for index in span.range { kinds[index] = span.kind } }
            return kinds
        }
        let whole = kinds(SyntaxHighlight.spans(in: code, language: "swift"))
        for piece in [1, 2, 3, 7, 40] {
            var lexer = SyntaxHighlight.Lexer(code, language: "swift")
            var all: [SyntaxHighlight.Span] = []
            var start = 0
            while start < length {
                let end = min(length, start + piece)
                let spans = lexer.spans(upTo: end)
                for span in spans { XCTAssertTrue(span.range.lowerBound >= start && span.range.upperBound <= end, "\(span) in \(start)..<\(end)") }
                all += spans
                start = end
            }
            assertWellFormed(all, length: length)
            XCTAssertEqual(kinds(all), whole, "pieces of \(piece)")
        }
    }

    func testLimit() {
        var lexer = SyntaxHighlight.Lexer("let a = 1; let b = 2", language: "swift", limit: 5)
        XCTAssertEqual(lexer.spans(upTo: .max), [.init(.keyword, 0..<3)])
        XCTAssertEqual(SyntaxHighlight.spans(in: "", language: "swift"), [])
    }

    // MARK: - Speed

    /// Code inside a string that never closes, opened again and again: on
    /// each line, and on one. Looked for from each, it took seconds here.
    func testInterpolationsNeverClosedAreReadOnce() {
        let start = "import Foundation\nlet a = 1\n"
        let hostile = [
            "lines": start + String(repeating: "\")\\(\n", count: 40_000),
            "one line": start + "\"" + String(repeating: "\\(", count: 80_000),
            "strings on one line": start + String(repeating: "\"\\(\" ", count: 40_000),
            "template": start + "`" + String(repeating: "${ ", count: 50_000),
            "templates": start + String(repeating: "`${` \n", count: 30_000)
        ]
        for (name, text) in hostile {
            for language in ["swift", "js", nil] {
                let began = ContinuousClock.now
                var lexer = SyntaxHighlight.Lexer(text, language: language)
                _ = lexer.spans(upTo: 4_000)
                assertWellFormed(lexer.spans(upTo: .max), length: (text as NSString).length, name)
                let took = ContinuousClock.now - began
                XCTAssertLessThan(took, .seconds(1), "\(name) in \(language ?? "none"): \(took)")
            }
        }
    }

    /// Tests run unoptimized: the bound is far over the 0.1 ms a preview's
    /// first 4,000 characters are read in once optimized, and catches a
    /// reading that is no longer in one pass.
    func testLongTextsReadInOnePass() {
        let line = "    let value = compute(name: \"Camille\", count: 42) // a note\n"
        let long = String(repeating: line, count: 60_000 / line.count)
        // Each opens, thousands of times, what never closes.
        let hostile = ["`${ \n", "#\"a \n", "'\\", "\"\\(", "#", "\"\"\" \\", "/*", "<'a ", "$( \"\\\"", "((((", "a:  "].map {
            String(repeating: $0, count: 30_000 / $0.count)
        }
        for text in [long] + hostile {
            for language in ["swift", "sh", nil] {
                let start = ContinuousClock.now
                assertWellFormed(SyntaxHighlight.spans(in: text, language: language), length: (text as NSString).length)
                XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "\(text.prefix(6)) in \(language ?? "none")")
            }
        }
    }
}
