import CryptoKit
@testable import SkilliCore
import XCTest

final class ImportFileTests: XCTestCase {
    private typealias F = ImportFixtures

    private func failure(_ data: Data, _ name: String, passphrase: String? = nil) -> ImportFailure? {
        do {
            _ = try ImportFile.read(data, name: name, passphrase: passphrase)
            return nil
        } catch {
            return error as? ImportFailure
        }
    }

    // MARK: - Keys

    /// RFC 7914, section 12.
    func testScrypt() {
        func key(_ passphrase: String, _ salt: String, _ n: Int, _ r: Int, _ p: Int) -> String {
            ImportScrypt.key(passphrase: Data(passphrase.utf8), salt: Data(salt.utf8), n: n, r: r, p: p, length: 64).read { F.hex(Data($0)) }
        }
        XCTAssertEqual(key("", "", 16, 1, 1), "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906")
        XCTAssertEqual(key("password", "NaCl", 1_024, 8, 16), "fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b3731622eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640")
        XCTAssertEqual(key("pleaseletmein", "SodiumChloride", 16_384, 8, 1), "7023bdcb3afd7348461c06cd81fd38ebfda8fbba904f8e3ea9b543f6545da1f2d5432955613f0fcf62d49705242a9af9e61e85dc0d651e40dfcf017b45575887")
    }

    /// A container made by Node's own scrypt, AES-GCM and gzip, with the
    /// 16-byte IV Raycast writes: not by the code under test.
    func testAContainerMadeElsewhereOpens() throws {
        let file = try XCTUnwrap(Data(base64Encoded: """
        UkFZQ0ZHMwp8AAAAH4sIAAAAAAAAEz3ISwqDMAAE0LvMOshM4jcH6T7GSAW1wUihiHcvdNHlexdKfKYtPNJRltcO7wxCzn/CVqwIg7TH45PPX15Y3vAQJVk51WrUqlOvQUGjoiYlzTAoYT3hQVK0dKzZsGXHngMDR0ZOTJxx319QQY4ZiQAAACEDVp4WNMbnMbi9hxbrgT8SUGmBbBGf/OH+zx+KdoMObO3rNK2lQLlk38Kygw4e4fTS2Dr5Yyi1lhgaYhoFlvJbLeJQFOoSCK494Rn2Kc4mfZGQrxdrntqPotEWc//TjAw1Qlcxa15vE/9OYCBFtFRYShwUixf5HckBAHhmwZ98vW4yCw==
        """))
        let contents = try ImportFile.read(file, name: "Raycast.rayconfig", passphrase: "correct horse")
        XCTAssertEqual(contents, ImportContents(source: .raycast, snippets: [.init(name: "Sign-off", keyword: ";so", text: "Best,\nMargot Martin")]))
    }

    // MARK: - Raycast

    func testEveryRaycastFormatReadsTheSame() throws {
        let expected = try ImportFile.read(F.export, name: "x.json")
        XCTAssertEqual(expected.source, .raycast)
        XCTAssertEqual(expected.snippets.map(\.name), ["Signature", "Order"])
        XCTAssertEqual(expected.links.map(\.link), ["https://example.com/search?q={Query}", "file:///Users/me/notes"])
        XCTAssertEqual(expected.copies.map(\.content), [.text("Bonjour Camille")])
        let files: [(String, Data)] = [
            ("container", F.container(F.export)), ("its header not gzipped", F.container(F.export, plainHeader: true)),
            ("version 1", F.envelope(F.export, version: 1)), ("version 2", F.envelope(F.export, version: 2)),
            ("version 2, gzipped", F.gzipped(F.envelope(F.export, version: 2))), ("Raycast 1", F.gzipped(F.export)),
            ("container, encrypted", F.container(F.export, encrypted: true)),
            ("version 1, encrypted", F.gzipped(F.envelope(F.export, version: 1, encrypted: true))),
            ("version 2, encrypted", F.envelope(F.export, version: 2, encrypted: true))
        ]
        for (name, file) in files {
            XCTAssertEqual(try ImportFile.read(file, name: "Raycast.rayconfig", passphrase: F.passphrase), expected, name)
        }
    }

    func testAnEncryptedFileAsksForItsPassphrase() {
        let file = F.container(F.export, encrypted: true)
        XCTAssertEqual(failure(file, "a.rayconfig"), .passphraseNeeded)
        XCTAssertEqual(failure(file, "a.rayconfig", passphrase: ""), .passphraseNeeded)
        XCTAssertEqual(failure(file, "a.rayconfig", passphrase: "wrong horse"), .wrongPassphrase)
        // One byte changed: refused, whatever the passphrase.
        var changed = file
        changed[changed.count - 20] ^= 1
        XCTAssertEqual(failure(changed, "a.rayconfig", passphrase: F.passphrase), .wrongPassphrase)
    }

    func testRaycast1EncryptionIsSaidWithWhatToDo() {
        let blocks = Data((0..<64).map { UInt8(truncatingIfNeeded: $0 &* 151 &+ 200) })
        XCTAssertEqual(failure(blocks, "Raycast.rayconfig"), .oldEncryption)
        XCTAssertEqual(failure(Data("Salted__".utf8) + blocks, "Raycast.rayconfig"), .oldEncryption)
        XCTAssertTrue(ImportFailure.oldEncryption.localizedDescription.contains("Export Snippets"))
        XCTAssertEqual(failure(blocks, "photo.bin"), .unknown)
    }

    func testRaycast1Categories() throws {
        let file = F.gzipped(F.json(["builtin_package_snippets": ["snippets": [["name": "Hi", "text": "Hello", "keyword": ";hi"]]],
                                     "builtin_package_quicklinks": ["quicklinks": [["name": "Home", "link": "https://example.com"]]]]))
        let contents = try ImportFile.read(file, name: "Raycast.rayconfig")
        XCTAssertEqual(contents.snippets, [.init(name: "Hi", keyword: ";hi", text: "Hello")])
        XCTAssertEqual(contents.links, [.init(name: "Home", link: "https://example.com")])
    }

    func testDamagedAndNewerFilesAreRefused() {
        let file = F.container(F.export)
        XCTAssertEqual(failure(file.prefix(file.count - 30), "a.rayconfig"), .damaged, "cut short")
        XCTAssertEqual(failure(file.prefix(10), "a.rayconfig"), .damaged)
        XCTAssertEqual(failure(Data("RAYCFG3\n".utf8) + F.little(0x7FFF_FFFF, 4) + Data([1]), "a.rayconfig"), .damaged, "a header longer than the file")
        XCTAssertEqual(failure(F.container(F.export, version: 4), "a.rayconfig"), .newerRaycast)
        XCTAssertEqual(failure(Data("RAYCFG4\n".utf8) + Data(count: 40), "a.rayconfig"), .newerRaycast)
        var changed = F.gzipped(F.export)
        changed[changed.count - 6] ^= 1
        XCTAssertEqual(failure(changed, "a.rayconfig"), .damaged, "the checksum")
        XCTAssertEqual(failure(F.gzipped(Data("{\"snippets\": [{\"text\": \"a\0b\"}]}".utf8)), "a.rayconfig"), .damaged, "a NUL in the JSON")
        XCTAssertEqual(failure(Data("{\"snippets\": \0}".utf8), "a.json"), .damaged)
        XCTAssertEqual(failure(F.envelope(Data("{}".utf8), version: 9), "a.rayconfig"), .newerRaycast)
        XCTAssertEqual(failure(F.json(["schemaVersion": 2, "data": "zz"]), "a.rayconfig"), .damaged)
        XCTAssertEqual(failure(F.json(["schemaVersion": 2, "data": "00", "encryption": "yes"]), "a.rayconfig"), .damaged, "never read as not encrypted")
    }

    func testSizesAreBounded() {
        XCTAssertEqual(failure(Data(count: ImportFile.largest + 1), "a.rayconfig"), .tooLarge)
        let bomb = Data(count: ImportFile.largestUnpacked + 1)
        XCTAssertLessThan(F.gzipped(bomb).count, 100_000)
        XCTAssertEqual(failure(F.gzipped(bomb), "a.rayconfig"), .tooLarge)
        XCTAssertEqual(failure(F.container(bomb), "a.rayconfig"), .tooLarge)
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: bomb)]), "a.alfredsnippets"), .tooLarge)
        // It says it is small: stopped as it unpacks.
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: bomb, saysSize: 10)]), "a.alfredsnippets"), .tooLarge)
        // Each fits, not all together.
        let part = Data(count: ImportFile.largestUnpacked / 2)
        XCTAssertEqual(failure(F.zip((0..<3).map { .init(name: "\($0).json", data: part) }), "a.alfredsnippets"), .tooLarge)
        let many = F.json((0...ImportFile.mostEntries).map { ["name": "n\($0)", "text": "t"] })
        XCTAssertEqual(failure(many, "a.json"), .tooMany)
    }

    /// What a small file would become, refused before it is made.
    func testWhatIsRepeatedIsCountedBeforeItIsMade() throws {
        // A long prefix on every keyword.
        let snippets = (0..<200).map { ["name": "n\($0)", "keyword": "k\($0)", "snippet": "t"] }
        XCTAssertEqual(try ImportFile.read(F.alfred(snippets, prefix: ";"), name: "a.alfredsnippets").snippets.count, 200)
        XCTAssertEqual(failure(F.alfred(snippets, prefix: String(repeating: "p", count: 100_000)), "a.alfredsnippets"), .tooLarge)
        XCTAssertEqual(failure(F.alfred(snippets, suffix: String(repeating: "s", count: 100_000)), "a.alfredsnippets"), .tooLarge)
        // One text for many triggers.
        let triggers = (0..<200).map { "\":t\($0)\"" }.joined(separator: ", ")
        let long = String(repeating: "x", count: 100_000)
        XCTAssertEqual(failure(Data("matches:\n  - triggers: [\(triggers)]\n    replace: \(long)\n".utf8), "a.yml"), .tooLarge)
        // One phrase, kept once in a binary plist, on every row.
        let rows = (0..<200).map { ["phrase": long, "shortcut": ";s\($0)"] }
        let plist = try PropertyListSerialization.data(fromPropertyList: rows, format: .binary, options: 0)
        XCTAssertLessThan(plist.count, 200_000)
        XCTAssertEqual(failure(plist, "a.plist"), .tooLarge)
    }

    func testTooManyIsSaidByEveryReader() throws {
        let many = ImportFile.mostEntries + 1
        let list = (0..<many).map { ["name": "n", "link": "l\($0)"] }
        XCTAssertEqual(failure(F.json(["quicklinks": list]), "a.json"), .tooMany)
        let half = Array(list.prefix(many / 2 + 1))
        XCTAssertEqual(failure(F.json(["quicklinks": half, "snippets": half.map { ["name": "n", "text": $0["link"] ?? ""] }]), "a.json"), .tooMany, "together")
        XCTAssertEqual(failure(Data("matches:\n".utf8) + Data(String(repeating: "- trigger: a\n", count: many).utf8), "a.yml"), .tooMany)
        XCTAssertEqual(failure(Data("matches:\n- replace: a\n  triggers: [\(Array(repeating: "b", count: many).joined(separator: ","))]\n".utf8), "a.yml"), .tooMany)
        XCTAssertEqual(failure(Data(String(repeating: ";a,b\n", count: many + 1).utf8), "a.csv"), .tooMany)
        XCTAssertEqual(failure(Data(String(repeating: "a line of a letter, long\n", count: many + 1).utf8), "letter.txt"), .unknown, "not a table at all")
        let rows = Array(repeating: ["phrase": "a", "shortcut": "b"], count: many)
        XCTAssertEqual(failure(try PropertyListSerialization.data(fromPropertyList: rows, format: .binary, options: 0), "a.plist"), .tooMany)
    }

    /// Counted as the list is read: what is wrong after the last one
    /// allowed is never reached, or the match would only be left out as
    /// unreadable.
    func testEspansoTriggersCountAsTheyAreRead() throws {
        let most = ImportFile.mostEntries
        func block(_ count: Int, _ end: String = "") -> String {
            "- replace: a\n  triggers:\n" + String(repeating: "    - b\n", count: count) + end
        }
        func inline(_ count: Int, _ end: String) -> String {
            "- replace: a\n  triggers: [" + String(repeating: "b,", count: count) + end + "\n"
        }
        func read(_ matches: String...) -> ImportFailure? { failure(Data(("matches:\n" + matches.joined()).utf8), "a.yml") }
        let broken = "    - \"no end\n"
        XCTAssertEqual(read(block(most + 1, broken)), .tooMany)
        XCTAssertEqual(read(inline(most + 1, "\"no end")), .tooMany)
        XCTAssertEqual(read(block(most / 2), block(most / 2 + 1, broken)), .tooMany, "with the matches before it")
        XCTAssertEqual(read(block(most / 2), inline(most / 2 + 1, "\"no end")), .tooMany)
        XCTAssertNil(read(block(most)), "the most allowed, each counted once")
        XCTAssertNil(read(inline(most - 1, "b]")))
        // Bytes too: 16 MB of one text under many triggers, then a long one.
        let long = String(repeating: "t", count: 8_000)
        let full = "- replace: \(long)\n  triggers:\n" + String(repeating: "    - b\n", count: 2_000)
        let trigger = String(repeating: "b", count: 1_000_000)
        XCTAssertNil(read(full))
        XCTAssertEqual(read(full, "- replace: a\n  triggers:\n    - \(trigger)\n" + broken), .tooLarge)
        XCTAssertEqual(read(full, "- replace: a\n  triggers: [\(trigger), \"no end\n"), .tooLarge)
    }

    // MARK: - Clipboard history

    func testCopies() throws {
        let png = F.png.base64EncodedString()
        func item(_ type: String, _ form: String, _ content: String) -> [String: String] { ["content": content, "contentType": form, "mimeType": type] }
        let entries: [[String: Any]] = [
            F.copy("Text", [F.words("Bonjour Camille"), item("text/html", "text", "<b>Bonjour</b>")], pinned: true),
            F.copy("Link", [item("text/uri-list", "text", "https://example.com/a")], at: "2026-10-07T12:00:00Z"),
            F.copy("Shot", [item("image/png", "url", "file:///Users/me/Library/shot%201.png"), item("application/vnd.raycast.ocr", "text", "Total 12 €")]),
            F.copy("Path", [item("image/png", "url", "/Users/me/Library/shot.png")]),
            F.copy("Inside", [item("image/png", "blob", png)]),
            F.copy("Photo", [item("image/jpeg", "url", "/Users/me/Library/photo.jpg")]),
            F.copy("report.pdf", [item("text/uri-list", "text", "file:///Users/me/report.pdf")]),
            F.copy("report.pdf", [F.words("report.pdf"), item("application/pdf", "url", "/Users/me/report.pdf")]),
            ["title": "Nothing", "items": []]
        ]
        let copies = try ImportFile.read(F.container(F.json(["clipboardHistory": ["clipboardEntries": entries]])), name: "a.rayconfig").copies
        XCTAssertEqual(copies.map(\.content), [.text("Bonjour Camille"), .text("https://example.com/a"), .pictureFile("/Users/me/Library/shot 1.png"),
                                               .pictureFile("/Users/me/Library/shot.png"), .picture(F.png), .otherPicture, .files, .files, .nothing])
        XCTAssertEqual(copies.map(\.pinned), [true] + Array(repeating: false, count: 8))
        XCTAssertEqual(copies[2].ocr, "Total 12 €")
        XCTAssertEqual(copies[0].appName, "Notes")
        XCTAssertEqual(try XCTUnwrap(copies[0].copiedAt).timeIntervalSince1970, 1_791_374_400.25, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(copies[1].copiedAt).timeIntervalSince1970, 1_791_374_400, accuracy: 0.01)
        XCTAssertNil(copies[8].copiedAt)
    }

    // MARK: - Alfred

    func testAlfred() throws {
        let snippets: [[String: Any]] = [["name": "Address", "keyword": "addr", "snippet": "12 rue des Lilas", "uid": "1", "dontautoexpand": false],
                                         ["name": "Quiet", "keyword": "q1", "snippet": "Shh", "dontautoexpand": true],
                                         ["name": "", "keyword": "", "snippet": "No name\nat all"]]
        let contents = try ImportFile.read(F.alfred(snippets, prefix: ";", suffix: "!"), name: "Work.alfredsnippets")
        XCTAssertEqual(contents.source, .alfred)
        XCTAssertEqual(contents.snippets, [.init(name: "Address", keyword: ";addr!", text: "12 rue des Lilas"),
                                           .init(name: "Quiet", keyword: ";q1!", text: "Shh", expands: false),
                                           .init(name: "No name at all", keyword: "", text: "No name\nat all")])
        // Without its info.plist, a snippet that is not JSON, and one stored as it is.
        let loose = F.zip([.init(name: "a.json", data: F.json(["alfredsnippet": snippets[0]]), stored: true), .init(name: "b.json", data: Data("{".utf8)),
                           .init(name: "__MACOSX/._a.json", data: Data("x".utf8)), .init(name: "icon.png", data: F.png)])
        let read = try ImportFile.read(loose, name: "a.zip")
        XCTAssertEqual(read.snippets.map(\.keyword), ["addr"])
        XCTAssertEqual(read.skipped, [.init(kind: .snippet, name: "b.json", reason: .unreadable)])
        XCTAssertEqual(try ImportFile.read(F.json(["alfredsnippet": snippets[0]]), name: "a.json").source, .alfred, "one out of its archive")
    }

    func testZipsThatAreNotHonestAreRefused() {
        let good = F.alfred([["name": "A", "keyword": ";a1", "snippet": "a"]])
        XCTAssertNil(failure(good, "a.alfredsnippets"))
        for name in ["../../evil.json", "/etc/evil.json", "a/../../b.json", "a\\b.json", "a\u{1}.json"] {
            XCTAssertEqual(failure(F.zip([.init(name: name, data: Data("{}".utf8))]), "a.alfredsnippets"), .damaged, name)
        }
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: Data("{}".utf8), flags: 1)]), "a.alfredsnippets"), .damaged, "encrypted")
        XCTAssertEqual(failure(good.prefix(good.count - 12), "a.alfredsnippets"), .damaged, "cut short")
        let json = F.json(["alfredsnippet": ["name": "A", "snippet": "a"]])
        XCTAssertNil(failure(F.zip([.init(name: "a.json", data: json, mode: 0o100_644)]), "a.alfredsnippets"))
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: json, mode: 0o120_777)]), "a.alfredsnippets"), .damaged, "a link")
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: json, localName: "b.json")]), "a.alfredsnippets"), .damaged, "two names")
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: json, localName: "longer.json")]), "a.alfredsnippets"), .damaged)
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: json, localFlags: 1)]), "a.alfredsnippets"), .damaged, "encrypted in one place")
        for file: F.ZipFile in [.init(name: "a.json", data: json, localCRC: 1), .init(name: "a.json", data: json, localPacked: 1),
                                .init(name: "a.json", data: json, localSize: 1)] {
            XCTAssertEqual(failure(F.zip([file]), "a.alfredsnippets"), .damaged, "a checksum or a size said twice")
        }
        // Written as it was made: they come after the file, its header has none.
        XCTAssertNil(failure(F.zip([.init(name: "a.json", data: json, flags: 8, localCRC: 0, localPacked: 0, localSize: 0)]), "a.alfredsnippets"))
        XCTAssertEqual(failure(F.zip([.init(name: "a.json", data: Data("{}".utf8), saysSize: 400)]), "a.alfredsnippets"), .damaged)
        XCTAssertEqual(failure(F.zip([.init(name: "notes.txt", data: Data("x".utf8))]), "a.zip"), .unknown)
        XCTAssertEqual(failure(F.zip([]), "a.alfredsnippets"), .unknown)
        // Every byte of the directory changed in turn: refused or read,
        // never a crash.
        for index in good.indices {
            var changed = good
            changed[index] ^= 0xFF
            _ = failure(changed, "a.alfredsnippets")
        }
    }

    // MARK: - macOS, Espanso, tables

    func testTextReplacements() throws {
        let rows = [["phrase": "On my way!", "shortcut": "omw"], ["phrase": "12 rue des Lilas\n75011 Paris", "shortcut": ";addr"]]
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            let file = try PropertyListSerialization.data(fromPropertyList: rows, format: format, options: 0)
            // Told by its bytes, whatever its name.
            let contents = try ImportFile.read(file, name: "Text Substitutions")
            XCTAssertEqual(contents.source, .textReplacements)
            XCTAssertEqual(contents.snippets, [.init(name: "On my way!", keyword: "omw", text: "On my way!"),
                                               .init(name: "12 rue des Lilas 75011 Paris", keyword: ";addr", text: "12 rue des Lilas\n75011 Paris")])
        }
        let other = try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "x"], format: .xml, options: 0)
        XCTAssertEqual(failure(other, "Info.plist"), .unknown)
        XCTAssertEqual(failure(Data("<?xml version=\"1.0\"?><plist><array><dict>".utf8), "a.plist"), .damaged)
    }

    func testEspanso() throws {
        let file = #"""
        # Margot's matches
        global_vars:
          - name: me
        matches:
          # greetings
          - trigger: ":hi"   # a comment
            replace: Hello there
          - trigger: ':it'
            label: "Quoted \"label\""
            replace: "it's\t\u00e9t\u00e9 $|$!"
          - triggers: [":a1", ':b2', c3]
            replace: 'it''s'
          - triggers:
              - ":d4"
              - :e5
            replace: |
              Best,

                Margot #1
            word: true
          - replace: >-
              one
              two
            trigger: ":fold"
          - trigger: ":now"
            replace: "{{date}}"
            vars:
              - name: date
                type: date
          - trigger: ":glob"
            replace: "Hi {{me}}"
          - regex: ":x(.*)"
            replace: "y"
          - trigger: ":pic"
            image_path: "/Users/me/cat.png"
          - trigger: ":long"
            replace: one
              two
        other:
          - trigger: ":no"
            replace: no
        """#
        let contents = try ImportFile.read(Data(file.utf8), name: "base.yml")
        XCTAssertEqual(contents.source, .espanso)
        XCTAssertEqual(contents.snippets.map(\.keyword), [":hi", ":it", ":a1", ":b2", "c3", ":d4", ":e5", ":fold"])
        XCTAssertEqual(contents.snippets.map(\.text), ["Hello there", "it's\tété {cursor}!", "it's", "it's", "it's", "Best,\n\n  Margot #1\n",
                                                       "Best,\n\n  Margot #1\n", "one two"])
        XCTAssertEqual(contents.snippets[1].name, "Quoted \"label\"")
        XCTAssertEqual(contents.skipped.map(\.name), [":now", ":glob", "A match", ":pic", ":long"])
        XCTAssertEqual(contents.skipped.map(\.reason), [.needs("Espanso's “vars”"), .needs("Espanso's variables"), .needs("Espanso's “regex”"),
                                                        .needs("Espanso's “image_path”"), .unreadable])
        let flat = try ImportFile.read(Data("matches:\n- trigger: ':a1'\n  replace: b\n".utf8), name: "a.yaml")
        XCTAssertEqual(flat.snippets.map(\.text), ["b"], "the dashes at the key's own indent")
        XCTAssertEqual(failure(Data("name: x\n".utf8), "a.yml"), .damaged)
        XCTAssertEqual(failure(Data("matches:\n\t- trigger: a\n".utf8), "a.yml"), .damaged)
    }

    func testTables() throws {
        let named = "\u{FEFF}Name,Text,Keyword\r\n\"Sign, off\",\"Best,\r\n\"\"Margot\"\"\",;so\r\n\r\nEmpty,,;e1\r\n"
        let contents = try ImportFile.read(Data(named.utf8), name: "snippets.csv")
        XCTAssertEqual(contents.source, .table)
        XCTAssertEqual(contents.snippets, [.init(name: "Sign, off", keyword: ";so", text: "Best,\n\"Margot\""), .init(name: "Empty", keyword: ";e1", text: "")])
        XCTAssertEqual(try ImportFile.read(Data(";so,Best\n;hi,Hello".utf8), name: "a.csv").snippets.map(\.keyword), [";so", ";hi"], "no names: keyword, text")
        XCTAssertEqual(try ImportFile.read(Data("Sign-off\t;so\tBest, Margot".utf8), name: "a.tsv").snippets,
                       [.init(name: "Sign-off", keyword: ";so", text: "Best, Margot")])
        XCTAssertEqual(try ImportFile.read(Data("raccourci;texte\n:so;Bien à vous".utf8), name: "a.csv").snippets.map(\.text), ["Bien à vous"], "Excel in French")
        XCTAssertEqual(failure(Data("a,\"b".utf8), "a.csv"), .damaged)
        XCTAssertEqual(failure(Data("one column".utf8), "a.csv"), .unknown)
        XCTAssertEqual(failure(Data("Dear Camille, how are you?".utf8), "letter.txt"), .unknown)
        XCTAssertEqual(failure(Data("  \n".utf8), "a.csv"), .nothing)
        XCTAssertEqual(failure(Data(), "a.csv"), .nothing)
        XCTAssertEqual(failure(Data("{}".utf8), "a.json"), .nothing)
    }
}
