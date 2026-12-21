#if os(macOS)
import AppKit

/// A corner of a selected picture, which resizes it.
enum PictureCorner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight

    /// Which way the corner points: -1 or 1 on each axis (y runs down the page).
    var direction: CGVector {
        switch self {
        case .topLeft: CGVector(dx: -1, dy: -1)
        case .topRight: CGVector(dx: 1, dy: -1)
        case .bottomLeft: CGVector(dx: -1, dy: 1)
        case .bottomRight: CGVector(dx: 1, dy: 1)
        }
    }

    func point(of rect: CGRect) -> CGPoint {
        CGPoint(x: direction.dx < 0 ? rect.minX : rect.maxX, y: direction.dy < 0 ? rect.minY : rect.maxY)
    }

    var cursor: NSCursor {
        guard #available(macOS 15.0, *) else { return .crosshair }
        let position: NSCursor.FrameResizePosition = switch self {
        case .topLeft: .topLeft
        case .topRight: .topRight
        case .bottomLeft: .bottomLeft
        case .bottomRight: .bottomRight
        }
        return .frameResize(position: position, directions: .all)
    }
}

/// Where a dragged picture may go, in page points.
struct PictureLimits {
    /// How much of a picture always stays on a page, so it can be seen and reached again.
    private static let reachable: CGFloat = 40

    /// The whole page, or on a PDF everything from its first page to its last.
    let area: CGRect
    /// The page at, or nearest to, a point: on a PDF nothing in the gaps between pages is drawn.
    var page: (CGPoint) -> CGRect = { _ in .infinite }

    /// `frame`, moved no further than it takes to be somewhere it may go.
    func keeping(_ frame: CGRect) -> CGRect {
        let page = page(CGPoint(x: frame.midX, y: frame.midY)).intersection(area)
        let high = min(Self.reachable, frame.height)
        var kept = frame
        kept.origin.x = min(max(frame.minX, page.minX - frame.width + Self.reachable), page.maxX - Self.reachable)
        kept.origin.y = max(min(max(frame.minY, page.minY - frame.height + high), page.maxY - high), area.minY)
        return kept
    }

    /// `frame` with `corner` dragged by (`dx`, `dy`). It keeps its proportions, following the drag along its
    /// diagonal, and the opposite corner stays put, so it stops growing or shrinking at the limits.
    func resizing(_ frame: CGRect, corner: PictureCorner, dx: CGFloat, dy: CGFloat) -> CGRect {
        let way = corner.direction
        let aspect = frame.height / max(frame.width, 1)
        func sized(_ width: CGFloat) -> CGRect {
            let height = width * aspect
            return CGRect(x: way.dx < 0 ? frame.maxX - width : frame.minX, y: way.dy < 0 ? frame.maxY - height : frame.minY,
                          width: width, height: height)
        }
        func fits(_ width: CGFloat) -> Bool { keeping(sized(width)) == sized(width) }
        let along = (dx * way.dx + dy * way.dy * aspect) / (1 + aspect * aspect)
        let wanted = min(max(frame.width + along, min(40, frame.width)), max(InkDocument.pageWidth * 1.5, frame.width))
        guard !fits(wanted) else { return sized(wanted) }
        // The size nearest to it that fits, found by halving.
        var good = frame.width, bad = wanted
        for _ in 0..<20 {
            let middle = (good + bad) / 2
            if fits(middle) { good = middle } else { bad = middle }
        }
        return sized(good)
    }
}

/// The border and corner handles around the selected picture. While it is dragged this also shows the
/// picture itself, so the page below is drawn again only when the drag starts and ends.
/// The writing surface handles the pointer.
final class PictureSelectionView: NSView {
    private static let handle: CGFloat = 10
    private static let margin: CGFloat = 8

    /// The picture being dragged (nil: only the border and handles).
    var picture: CGImage? {
        didSet { if picture !== oldValue { needsDisplay = true } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Goes around `rect`, in the superview's coordinates.
    func surround(_ rect: CGRect) {
        let outer = rect.insetBy(dx: -Self.margin, dy: -Self.margin)
        if outer.size != frame.size { needsDisplay = true }
        frame = outer
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds.insetBy(dx: Self.margin, dy: Self.margin)
        if let picture {
            // Fills the frame the way the page draws it (`InkRenderer.compose`).
            let fill = max(rect.width / CGFloat(picture.width), rect.height / CGFloat(picture.height))
            let size = CGSize(width: CGFloat(picture.width) * fill, height: CGFloat(picture.height) * fill)
            context.saveGState()
            context.clip(to: rect)
            context.draw(picture, in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                             width: size.width, height: size.height))
            context.restoreGState()
        }
        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.setLineWidth(2)
        context.stroke(rect)
        context.setFillColor(.white)
        for corner in PictureCorner.allCases {
            let point = corner.point(of: rect)
            let knob = CGRect(x: point.x - Self.handle / 2, y: point.y - Self.handle / 2, width: Self.handle, height: Self.handle)
            context.fillEllipse(in: knob)
            context.strokeEllipse(in: knob)
        }
    }
}
#endif
