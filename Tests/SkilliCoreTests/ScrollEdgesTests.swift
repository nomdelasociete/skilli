import XCTest
@testable import SkilliCore

/// A list 368 points high, rows of 46.
final class ScrollEdgesTests: XCTestCase {
    private func edges(at offset: Double, content: Double, selected: Int? = nil) -> [Double] {
        let row = selected.map { Double($0) * 46...Double($0 + 1) * 46 }
        let edges = ScrollEdges(visible: offset...offset + 368, content: content, depth: 22, selected: row)
        return [edges.top, edges.bottom]
    }

    func testNothingFadesWhenEveryRowFits() {
        XCTAssertEqual(edges(at: 0, content: 368), [0, 0])
        // Fewer rows than the list is high, and a bounce past either end.
        XCTAssertEqual(edges(at: 0, content: 92), [0, 0])
        XCTAssertEqual(edges(at: -30, content: 368), [0, 0])
        XCTAssertEqual(ScrollEdges(visible: 0...368, content: 368, depth: 22), .none)
    }

    func testOnlyTheEdgesThatHideRowsFade() {
        XCTAssertEqual(edges(at: 0, content: 920), [0, 22])
        XCTAssertEqual(edges(at: 200, content: 920), [22, 22])
        XCTAssertEqual(edges(at: 552, content: 920), [22, 0])
        XCTAssertEqual(edges(at: 600, content: 920), [22, 0])
    }

    func testGrowsWithWhatIsHidden() {
        XCTAssertEqual(edges(at: 5, content: 920), [5, 22])
        XCTAssertEqual(edges(at: 542, content: 920), [22, 10])
        XCTAssertEqual(edges(at: 0.3, content: 920), [0, 22])
    }

    func testTheSelectedRowAtAnEdgeIsNotDimmed() {
        // ↓ to the ninth row: it rests on the bottom edge.
        XCTAssertEqual(edges(at: 46, content: 920, selected: 8), [22, 0])
        // ↑ back to the row on the top edge.
        XCTAssertEqual(edges(at: 46, content: 920, selected: 1), [0, 22])
        // Scrolled on, it fades as it leaves.
        XCTAssertEqual(edges(at: 56, content: 920, selected: 1), [10, 22])
        // Away from both edges it changes nothing.
        XCTAssertEqual(edges(at: 46, content: 920, selected: 4), [22, 22])
        XCTAssertEqual(edges(at: 200, content: 920, selected: 0), [22, 22])
    }
}
