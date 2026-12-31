/// How deep a scrolled list fades out at its top and bottom edges, in
/// points: nothing where nothing is hidden, growing with what is, so a
/// fade comes in as the list moves and never pops.
public struct ScrollEdges: Equatable, Sendable {
    public let top: Double
    public let bottom: Double

    public static let none = ScrollEdges(top: 0, bottom: 0)

    private init(top: Double, bottom: Double) {
        self.top = top
        self.bottom = bottom
    }

    /// `visible`: the part of the content in view, from its top down;
    /// `content`: the content's height; `depth`: the deepest a fade gets.
    /// `selected`: the selected row, never dimmed: a row resting against
    /// an edge (↓ past the last row in view leaves it there) has no fade
    /// over it, one scrolled through the edge fades as it leaves.
    public init(visible: ClosedRange<Double>, content: Double, depth: Double, selected: ClosedRange<Double>? = nil) {
        // Every row fits: nothing fades, even pulled past an end.
        guard content > visible.upperBound - visible.lowerBound else {
            (top, bottom) = (0, 0)
            return
        }
        // Under half a point nothing shows (rounding, the end of a bounce).
        func fade(_ hidden: Double, _ gap: Double?) -> Double {
            let fade = min(depth, hidden, abs(gap ?? depth))
            return fade < 0.5 ? 0 : fade
        }
        top = fade(visible.lowerBound, selected.map { $0.lowerBound - visible.lowerBound })
        bottom = fade(content - visible.upperBound, selected.map { visible.upperBound - $0.upperBound })
    }
}
