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

/// Where a dragged picture goes, in page points. The limits match the iPad's.
enum PictureMove {
    /// How much of a picture always stays on the page, so it can be reached again.
    private static let reachable: CGFloat = 40

    static func moved(_ frame: CGRect, dx: CGFloat, dy: CGFloat, on page: CGRect) -> CGRect {
        var frame = frame.offsetBy(dx: dx, dy: dy)
        frame.origin.x = min(max(frame.minX, page.minX - frame.width + reachable), page.maxX - reachable)
        frame.origin.y = max(min(frame.minY, page.maxY - reachable), page.minY)
        return frame
    }

    /// Keeps the picture's proportions; the corner opposite the dragged one stays put.
    static func resized(_ frame: CGRect, corner: PictureCorner, dx: CGFloat, dy: CGFloat, on page: CGRect) -> CGRect {
        let aspect = frame.height / max(frame.width, 1)
        let way = corner.direction
        let width = min(max(frame.width + max(dx * way.dx, dy * way.dy / max(aspect, 0.01)), min(40, frame.width)), InkDocument.pageWidth * 1.5)
        let size = CGSize(width: width, height: width * aspect)
        let resized = CGRect(x: way.dx < 0 ? frame.maxX - size.width : frame.minX,
                             y: way.dy < 0 ? frame.maxY - size.height : frame.minY,
                             width: size.width, height: size.height)
        return moved(resized, dx: 0, dy: 0, on: page)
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
