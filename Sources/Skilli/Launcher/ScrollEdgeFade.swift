import AppKit
import SkilliCore

/// Fades a list's rows out at the edges that hide more of them
/// (`ScrollEdges` says how deep), instead of cutting through them. A mask
/// on the scroll view's own layer: the glass behind is not touched, and
/// what fades is the rows' alpha, the same in light and dark. While every
/// row fits there is no mask at all, so nothing more to draw.
@MainActor
final class ScrollEdgeFade: NSObject {
    /// About half a row: its words stay readable under it.
    static let depth: Double = 22

    private let scroll: NSScrollView
    private let table: NSTableView
    private let mask = CAGradientLayer()
    private(set) var edges = ScrollEdges.none

    /// `scroll` shows `table`. Follows its scrolling and both their sizes;
    /// the selection is told by `update`.
    init(_ scroll: NSScrollView, table: NSTableView) {
        self.scroll = scroll
        self.table = table
        super.init()
        scroll.wantsLayer = true
        // From the top down: the scroll view is flipped, its layer's top
        // is y 0 (as `PreviewText`'s).
        let top: CGFloat = scroll.isFlipped ? 0 : 1
        mask.startPoint = CGPoint(x: 0.5, y: top)
        mask.endPoint = CGPoint(x: 0.5, y: 1 - top)
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.postsFrameChangedNotifications = true
        table.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(update), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(update), name: NSView.frameDidChangeNotification, object: scroll)
        center.addObserver(self, selector: #selector(update), name: NSView.frameDidChangeNotification, object: table)
        update()
    }

    /// On every key and every step of a scroll: a few comparisons, and the
    /// layer only when an edge changed.
    @objc func update() {
        let view = scroll.contentView.bounds
        guard view.height > 0 else { return }
        let row = table.selectedRow >= 0 ? table.rect(ofRow: table.selectedRow) : .zero
        let now = ScrollEdges(visible: view.minY...view.maxY, content: table.frame.height, depth: Self.depth,
                              selected: row.isEmpty ? nil : row.minY...row.maxY)
        guard now != edges || (now != .none && mask.frame != scroll.bounds) else { return }
        edges = now
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard now != .none else {
            scroll.layer?.mask = nil
            return
        }
        mask.frame = scroll.bounds
        let solid = NSColor.black.cgColor, clear = NSColor.clear.cgColor
        mask.colors = [now.top > 0 ? clear : solid, solid, solid, now.bottom > 0 ? clear : solid]
        mask.locations = [0, NSNumber(value: now.top / view.height), NSNumber(value: 1 - now.bottom / view.height), 1]
        if scroll.layer?.mask !== mask { scroll.layer?.mask = mask }
    }
}
