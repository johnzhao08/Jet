#if os(macOS)
import AppKit
import SwiftUI

/// A slim scroll bar along the right edge of the scroll view it sits in, for handwritten pages and PDFs.
/// The system's overlay scroller hides until you scroll (and can't be seen at all on some setups), so this one
/// always shows, and its thumb can be dragged. With `pages` it shows the page number while dragged.
/// Goes inside the scroll view's content (like `PDFScrollRestorer`) so it can find the scroll view.
struct PageScrollBar: NSViewRepresentable {
    /// The PDF's pages, for the page number bubble; nil on handwritten pages.
    var pages: PDFPages?
    /// Content points per page point.
    var scale: CGFloat = 1

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.pages = pages
        anchor.scale = scale
        anchor.attach()
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) { anchor.detach() }

    /// An invisible view in the content that puts the bar on its enclosing scroll view.
    final class Anchor: NSView {
        var pages: PDFPages?
        var scale: CGFloat = 1 { didSet { bar?.update() } }
        private var bar: PageScrollBarView?
        /// Set once SwiftUI has dismantled this view, so a late layout can't put a bar back.
        private var stopped = false

        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); attach() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
        override func layout() { super.layout(); attach() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Puts the bar on the scroll view this view is in, moving it if that is a different one now.
        func attach() {
            let scrollView = stopped || window == nil ? nil : enclosingScrollView
            guard bar == nil ? scrollView != nil : bar?.scrollView !== scrollView else { bar?.update(); return }
            bar?.stop()
            bar = nil
            guard let scrollView else { return }
            let bar = PageScrollBarView(scrollView: scrollView)
            bar.pageLabel = { [weak self] progress in self?.pageLabel(progress: progress) }
            scrollView.addSubview(bar, positioned: .above, relativeTo: nil)
            self.bar = bar
        }

        func detach() {
            stopped = true
            bar?.stop()
            bar = nil
        }

        /// The page at the top of the view when the PDF is at its top, and at the bottom when it is at its bottom.
        private func pageLabel(progress: CGFloat) -> String? {
            guard let pages, pages.count > 1, let clip = bar?.scrollView?.contentView, scale > 0 else { return nil }
            let y = (PageScrollBarView.top(of: clip) + clip.bounds.height * progress) / scale
            return "\(min(pages.firstPage(endingAfter: y), pages.count - 1) + 1) / \(pages.count)"
        }
    }
}

/// The bar itself: a subview of the scroll view, over its right edge. It takes the pointer only on the thumb,
/// so writing near the edge still reaches the page.
final class PageScrollBarView: NSView {
    private(set) weak var scrollView: NSScrollView?
    /// The page number to show for a place (0...1 down the content), or nil for none.
    var pageLabel: ((CGFloat) -> String?)?
    private let bubble = NSTextField(labelWithString: "")
    private var progress: CGFloat = 0
    /// The thumb's share of the track, as the visible share of the content.
    private var proportion: CGFloat = 1
    private var scrollable = false
    private var dragOffset: CGFloat?
    private var hovering = false
    private var tracking: NSTrackingArea?

    private static let width: CGFloat = 16
    private static let thumbWidth: CGFloat = 6
    private static let minThumb: CGFloat = 36
    private static let inset: CGFloat = 6

    init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        super.init(frame: .zero)
        wantsLayer = true
        bubble.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        bubble.textColor = .white
        bubble.alignment = .center
        bubble.wantsLayer = true
        bubble.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
        bubble.layer?.cornerRadius = 9
        bubble.isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.scrollBar)
        setAccessibilityOrientation(.vertical)
        setAccessibilityLabel("Page scroll bar")

        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        clip.documentView?.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(changed), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification,
                           object: clip.documentView)
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func stop() {
        finishDrag()
        NotificationCenter.default.removeObserver(self)
        bubble.removeFromSuperview()
        removeFromSuperview()
    }

    /// The distance from the top of the content to the top of the visible part.
    static func top(of clip: NSClipView) -> CGFloat {
        guard let document = clip.documentView else { return 0 }
        return document.isFlipped ? clip.bounds.minY : document.bounds.height - clip.bounds.maxY
    }

    @objc private func changed() { update() }

    /// Reads where the scroll view is and redraws the thumb there.
    func update() {
        guard let scrollView, let document = scrollView.contentView.documentView else { return }
        let clip = scrollView.contentView
        // Beside the clip view only, and clear of a horizontal scroller (below it, or laid over its bottom),
        // so that scroller keeps its own track.
        var edge = NSRect(x: clip.frame.maxX - Self.width, y: clip.frame.minY, width: Self.width, height: clip.frame.height)
        if let scroller = scrollView.horizontalScroller, scrollView.hasHorizontalScroller, !scroller.isHidden {
            let overlap = edge.intersection(scroller.frame)
            if !overlap.isNull, overlap.height > 0 {
                if scroller.frame.midY > edge.midY {
                    edge.size.height -= overlap.height
                } else {
                    edge.origin.y += overlap.height
                    edge.size.height -= overlap.height
                }
            }
        }
        if frame != edge { frame = edge }
        let range = document.bounds.height - clip.bounds.height
        scrollable = range > 1
        proportion = scrollable ? clip.bounds.height / document.bounds.height : 1
        if dragOffset == nil { progress = scrollable ? min(max(Self.top(of: clip) / range, 0), 1) : 0 }
        isHidden = !scrollable
        setAccessibilityValue(NSNumber(value: Double(progress)))
        needsDisplay = true
        // The arrow cursor follows the thumb.
        window?.invalidateCursorRects(for: self)
    }

    private var track: NSRect { bounds.insetBy(dx: 0, dy: Self.inset) }

    private var thumbFrame: NSRect {
        let track = track
        let height = min(track.height, max(Self.minThumb, track.height * proportion))
        let y = track.minY + progress * (track.height - height)
        let width = hovering || dragOffset != nil ? Self.thumbWidth + 2 : Self.thumbWidth
        return NSRect(x: bounds.width - width - 4, y: y, width: width, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard scrollable else { return }
        let active = hovering || dragOffset != nil
        if active {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: track.insetBy(dx: 3, dy: 0).offsetBy(dx: 1, dy: 0),
                         xRadius: 5, yRadius: 5).fill()
        }
        NSColor.labelColor.withAlphaComponent(active ? 0.55 : 0.35).setFill()
        let thumb = thumbFrame
        NSBezierPath(roundedRect: thumb, xRadius: thumb.width / 2, yRadius: thumb.width / 2).fill()
    }

    // MARK: Pointer

    /// Only the thumb (and a little around it) takes the pointer; the rest of the edge stays the page's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard scrollable, !isHidden, let superview else { return nil }
        // A horizontal scroller that appeared since the bar last laid itself out (zooming in) keeps its clicks.
        if let scrollView, scrollView.hasHorizontalScroller, let scroller = scrollView.horizontalScroller,
           !scroller.isHidden, scroller.frame.contains(scrollView.convert(point, from: superview)) {
            update()
            return nil
        }
        let local = convert(point, from: superview)
        return thumbFrame.insetBy(dx: -6, dy: -4).contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { setHovering(isOverThumb(event)) }
    override func mouseEntered(with event: NSEvent) { setHovering(isOverThumb(event)) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }

    private func isOverThumb(_ event: NSEvent) -> Bool {
        thumbFrame.insetBy(dx: -6, dy: -4).contains(convert(event.locationInWindow, from: nil))
    }

    private func setHovering(_ value: Bool) {
        guard hovering != value else { return }
        hovering = value
        needsDisplay = true
    }

    override func resetCursorRects() {
        if scrollable { addCursorRect(thumbFrame.insetBy(dx: -6, dy: -4), cursor: .arrow) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let scrollView else { return }
        // Relative to where the thumb was grabbed, so grabbing it off-center doesn't jump.
        dragOffset = convert(event.locationInWindow, from: nil).y - thumbFrame.minY
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOffset, let scrollView else { return }
        let track = track
        let travel = track.height - thumbFrame.height
        guard travel > 0 else { return }
        let y = convert(event.locationInWindow, from: nil).y - dragOffset
        progress = min(max((y - track.minY) / travel, 0), 1)
        scroll(to: progress, in: scrollView)
        window?.invalidateCursorRects(for: self)
        showBubble()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { finishDrag() }

    /// Ends a drag: on mouse up, or when the bar goes away in the middle of one.
    private func finishDrag() {
        guard dragOffset != nil else { return }
        dragOffset = nil
        bubble.isHidden = true
        bubble.removeFromSuperview()
        update()
        if let scrollView {
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        }
    }

    private func scroll(to progress: CGFloat, in scrollView: NSScrollView) {
        let clip = scrollView.contentView
        guard let document = clip.documentView else { return }
        let top = progress * max(0, document.bounds.height - clip.bounds.height)
        let y = document.isFlipped ? top : document.bounds.height - clip.bounds.height - top
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    /// The page number beside the thumb while it is dragged (PDFs only).
    private func showBubble() {
        guard let scrollView, let text = pageLabel?(progress) else { bubble.isHidden = true; return }
        if bubble.superview == nil { scrollView.addSubview(bubble, positioned: .above, relativeTo: self) }
        bubble.stringValue = text
        let size = bubble.intrinsicContentSize
        let width = size.width + 20, height = size.height + 4
        let thumb = scrollView.convert(thumbFrame, from: self)
        let midY = thumb.midY
        bubble.frame = NSRect(x: thumb.minX - width - 10, y: midY - height / 2, width: width, height: height)
        bubble.isHidden = false
    }

    // MARK: Accessibility

    override func accessibilityPerformIncrement() -> Bool { step(0.1) }
    override func accessibilityPerformDecrement() -> Bool { step(-0.1) }

    private func step(_ amount: CGFloat) -> Bool {
        guard scrollable, let scrollView else { return false }
        progress = min(max(progress + amount, 0), 1)
        scroll(to: progress, in: scrollView)
        return true
    }
}
#endif
