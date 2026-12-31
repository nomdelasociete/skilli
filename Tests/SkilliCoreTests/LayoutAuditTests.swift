import Foundation
import XCTest
@testable import SkilliCore

final class LayoutAuditTests: XCTestCase {
    private let flags = ["--demo", "--inspect"]
    private let frame = CGRect(x: 10, y: 20, width: 100, height: 40)

    private func root(_ children: [ViewNode], role: ViewNode.Role = .container) -> ViewNode {
        ViewNode(className: "Root", role: role, frame: frame, children: children)
    }

    func testInvocation() throws {
        XCTAssertNil(try InspectOptions.parse(["--benchmark", "--output", "check.json"]))
        let defaults = try XCTUnwrap(InspectOptions.parse(flags))
        XCTAssertEqual(defaults.mode, .launcher)
        XCTAssertEqual(defaults.appearance, .dark)
        XCTAssertEqual(defaults.query, "")
        XCTAssertNil(defaults.pane)
        XCTAssertNil(defaults.screenshotPath)
        XCTAssertNil(defaults.outputPath)
        for mode in InspectOptions.Mode.allCases {
            XCTAssertEqual(try InspectOptions.parse(flags + ["--mode", mode.rawValue])?.mode, mode)
        }
        let options = try XCTUnwrap(InspectOptions.parse(["--inspect", "--mode", "settings", "--pane", "Auto Quit",
                                                         "--appearance", "light", "--demo", "--screenshot", "demo.png",
                                                         "--output", "demo.json", "--query", "two words"]))
        XCTAssertEqual(options.pane, "Auto Quit")
        XCTAssertEqual(options.appearance, .light)
        XCTAssertEqual(options.query, "two words")
        XCTAssertEqual(options.screenshotPath, "demo.png")
        XCTAssertEqual(options.outputPath, "demo.json")
    }

    func testMalformedInvocationNeverFallsBackToNormal() {
        for args in [["--demo"], ["--inspect"], flags + ["--mode"], flags + ["--mode", "invalid"],
                     flags + ["--appearance", "blue"], flags + ["--pane", "keys"], flags + ["--benchmark"],
                     flags + ["--query", "--output", "out"], flags + ["--demo"], flags + ["--output", ""],
                     flags + ["--screenshot", "./same", "--output", "same"]] {
            XCTAssertThrowsError(try InspectOptions.parse(args), "\(args)")
        }
    }

    func testBoundsUseWindowCoordinatesAndIgnoreSmallBleeds() {
        let nodes = [2, 3].map { offset in
            ViewNode(className: "Row", role: .container, frame: frame.offsetBy(dx: CGFloat(offset), dy: 0))
        }
        let audit = LayoutAudit.inspect(root(nodes))
        XCTAssertEqual(audit.findings.map(\.kind), [.outOfBounds])
        XCTAssertEqual(audit.findings.first?.path, "/tree/children/1")
        XCTAssertEqual(audit.findings.first?.frame, nodes[1].frame)
        XCTAssertTrue(LayoutAudit.inspect(root(nodes, role: .scroll)).findings.isEmpty)
    }

    func testOverlapOnlyBetweenVisibleContent() {
        let nodes = [
            ViewNode(className: "Background", role: .decoration, frame: frame),
            ViewNode(className: "Overlay", role: .container, frame: frame),
            ViewNode(className: "Button", role: .control, title: "OK", frame: CGRect(x: 10, y: 20, width: 50, height: 40)),
            ViewNode(className: "Label", role: .text, frame: CGRect(x: 58, y: 20, width: 50, height: 40)),
            ViewNode(className: "Label", role: .text, frame: CGRect(x: 50, y: 20, width: 8, height: 20))
        ]
        let findings = LayoutAudit.inspect(root(nodes)).findings
        XCTAssertEqual(findings.map(\.kind), [.siblingOverlap])
        XCTAssertEqual(findings.first?.path, "/tree/children/4")
        XCTAssertEqual(findings.first?.frame, nodes[4].frame)
    }

    func testLabelsCanShareUnusedPadding() {
        let left = ViewNode(className: "Label", role: .text, text: "Size", frame: frame,
                            textFrame: CGRect(x: 10, y: 20, width: 30, height: 16))
        let right = ViewNode(className: "Label", role: .text, text: "8 words", frame: frame,
                             textFrame: CGRect(x: 54, y: 20, width: 56, height: 16))
        XCTAssertTrue(LayoutAudit.inspect(root([left, right])).findings.isEmpty)
    }

    func testTruncationAndControlNames() {
        let nodes = [
            ViewNode(className: "Label", role: .text, text: "Long label", frame: frame, isTruncated: true),
            ViewNode(className: "Button", role: .control, title: " ", frame: frame),
            ViewNode(className: "Field", role: .editable, text: "A value is not a label", frame: frame),
            ViewNode(className: "Field", role: .editable, accessibilityLabel: "Search", frame: frame)
        ]
        let findings = nodes.flatMap { LayoutAudit.inspect($0).findings }
        XCTAssertEqual(findings.map(\.kind), [.truncatedText, .missingAccessibilityLabel, .missingAccessibilityLabel])
        XCTAssertEqual(findings.map(\.severity), [.info, .warning, .warning])
    }

    func testHiddenAndScrolledAwayDescendantsCountButAreNotAudited() {
        let button = ViewNode(className: "Button", role: .control, frame: frame.offsetBy(dx: 0, dy: 80))
        let hidden = ViewNode(className: "Hidden", role: .container, frame: frame, isHidden: true, children: [button])
        let document = ViewNode(className: "Document", role: .container, frame: frame.union(button.frame), children: [button, button])
        let audit = LayoutAudit.inspect(root([hidden, document], role: .scroll))
        XCTAssertEqual(audit.nodeCount, 6)
        XCTAssertTrue(audit.findings.isEmpty)
    }

    func testReportJSON() throws {
        let options = try XCTUnwrap(InspectOptions.parse(flags + ["--query", "Camille"]))
        let tree = root([ViewNode(className: "Button", role: .control, identifier: "go", frame: frame)])
        let report = InspectReport(options: options, tree: tree, screenshotPath: nil)
        let data = try JSONEncoder().encode(report)
        XCTAssertEqual(try JSONDecoder().decode(InspectReport.self, from: data), report)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["screenshotPath"])
        XCTAssertEqual(json["mode"] as? String, "launcher")
        XCTAssertEqual(json["windowSize"] as? [Int], [100, 40])
        XCTAssertEqual(json["nodeCount"] as? Int, 2)
        XCTAssertEqual((json["findings"] as? [[String: Any]])?.first?["kind"] as? String, "missingAccessibilityLabel")
    }
}
