import Foundation
import AppKit
import SwiftUI
@testable import JetKit

// The Mac's page scroll bar: it finds the SwiftUI scroll view it sits in, shows without scrolling first,
// takes the pointer only on its thumb, and dragging the thumb scrolls the page. Real NSEvents go through a
// real off-screen window, as in InkHandChecks. Uses `expect` from main.swift.

@MainActor
private func allViews(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap { allViews(in: $0) } }

@MainActor
func checkPageScrollBar() {
    print("12i. Mac pages and PDFs have a scroll bar that always shows and can be dragged")
    _ = NSApplication.shared
    let size = NSSize(width: 400, height: 300)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let content = ScrollView(.vertical) {
        Color.white.frame(width: 400, height: 3000)
            .background { PageScrollBar() }
    }
    .scrollIndicators(.never, axes: .vertical)
    let host = NSHostingView(rootView: content)
    host.frame = NSRect(origin: .zero, size: size)
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    window.orderFrontRegardless()
    for _ in 0..<5 {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    let bar = allViews(in: host).compactMap { $0 as? PageScrollBarView }.first
    expect(bar != nil, "the bar is put on the scroll view")
    guard let bar, let scrollView = bar.scrollView else { return }
    expect(!bar.isHidden && bar.window != nil, "it shows before any scrolling")
    let barFrame = scrollView.convert(bar.bounds, from: bar)
    expect(abs(barFrame.maxX - scrollView.bounds.maxX) < 1 && barFrame.height > size.height - 2,
           "it runs down the right edge")

    func top() -> CGFloat { PageScrollBarView.top(of: scrollView.contentView) }
    func windowPoint(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: size.height - y) }
    var clock: TimeInterval = 1000
    func send(_ type: NSEvent.EventType, _ point: NSPoint) {
        clock += 0.01
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: clock,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        else { return }
        window.sendEvent(event)
    }

    expect(top() < 1, "the page starts at the top")
    let thumb = windowPoint(size.width - 6, 20)
    expect(host.hitTest(windowPoint(size.width - 6, 200)) !== bar, "the edge below the thumb stays the page's")
    expect(host.hitTest(thumb) === bar, "the thumb takes the pointer")

    send(.leftMouseDown, thumb)
    for step in 1...10 { send(.leftMouseDragged, windowPoint(size.width - 6, 20 + CGFloat(step) * 10)) }
    let midway = top()
    expect(midway > 100, "dragging the thumb down scrolls the page down (now \(Int(midway)))")
    for step in 1...10 { send(.leftMouseDragged, windowPoint(size.width - 6, 120 + CGFloat(step) * 30)) }
    send(.leftMouseUp, windowPoint(size.width - 6, 420))
    let range = (scrollView.documentView?.bounds.height ?? 0) - scrollView.contentView.bounds.height
    expect(abs(top() - range) < 1, "dragging it to the bottom reaches the end of the page")

    // Scrolling the page some other way moves the thumb.
    let clip = scrollView.contentView
    let document = clip.documentView!
    clip.scroll(to: NSPoint(x: 0, y: document.isFlipped ? 0 : document.bounds.height - clip.bounds.height))
    scrollView.reflectScrolledClipView(clip)
    expect(host.hitTest(thumb) === bar, "scrolling back to the top brings the thumb back up")
}

private final class FlippedDocument: NSView {
    override var isFlipped: Bool { true }
}

/// The bar follows its anchor to another scroll view, stays out of a horizontal scroller's track, and a drag
/// cut short by the bar going away still tells the scroll view the live scroll ended.
@MainActor
func checkPageScrollBarEdges() {
    print("12j. The Mac scroll bar moves with its page, leaves the horizontal scroller alone, and ends cut-short drags")
    _ = NSApplication.shared
    let size = NSSize(width: 400, height: 300)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let container = NSView(frame: NSRect(origin: .zero, size: size))
    window.contentView = container
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    window.orderFrontRegardless()

    func makeScrollView(x: CGFloat) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: x, y: 0, width: 200, height: 300))
        scroll.scrollerStyle = .legacy
        scroll.hasHorizontalScroller = true
        scroll.documentView = FlippedDocument(frame: NSRect(x: 0, y: 0, width: 600, height: 2000))
        container.addSubview(scroll)
        scroll.tile()
        return scroll
    }
    let first = makeScrollView(x: 0), second = makeScrollView(x: 200)
    func bars(in scroll: NSScrollView) -> [PageScrollBarView] { scroll.subviews.compactMap { $0 as? PageScrollBarView } }

    let anchor = PageScrollBar.Anchor(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    first.documentView?.addSubview(anchor)
    anchor.attach()
    expect(bars(in: first).count == 1, "the bar goes on the anchor's scroll view")
    if let bar = bars(in: first).first {
        let clip = first.contentView.frame
        expect(bar.frame.minY >= clip.minY - 0.5 && bar.frame.maxY <= clip.maxY + 0.5,
               "it stays beside the clip view, out of the horizontal scroller's track")
    }

    // Overlay scrollers lie over the clip view's bottom; the bar still stops above the horizontal one.
    let overlay = makeScrollView(x: 0)
    overlay.scrollerStyle = .overlay
    overlay.tile()
    let overlayAnchor = PageScrollBar.Anchor(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    overlay.documentView?.addSubview(overlayAnchor)
    overlayAnchor.attach()
    if let bar = bars(in: overlay).first, let scroller = overlay.horizontalScroller {
        expect(bar.frame.intersection(scroller.frame).height <= 0.5 && bar.frame.height > 200,
               "with overlay scrollers it stays clear of the horizontal scroller")
    } else {
        expect(false, "the overlay scroll view has a bar and a horizontal scroller")
    }
    overlayAnchor.detach()
    overlay.removeFromSuperview()

    // A horizontal scroller that turns on after the bar is placed (zooming in) still gets its clicks.
    let late = makeScrollView(x: 0)
    late.scrollerStyle = .overlay
    late.hasHorizontalScroller = false
    late.tile()
    let lateAnchor = PageScrollBar.Anchor(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    late.documentView?.addSubview(lateAnchor)
    lateAnchor.attach()
    // At the bottom, so the thumb sits where the scroller will be.
    let lateClip = late.contentView
    lateClip.scroll(to: NSPoint(x: 0, y: (lateClip.documentView?.bounds.height ?? 0) - lateClip.bounds.height))
    late.reflectScrolledClipView(lateClip)
    late.hasHorizontalScroller = true
    late.tile()
    if let bar = bars(in: late).first, let scroller = late.horizontalScroller {
        let corner = NSPoint(x: bar.frame.maxX - 6, y: scroller.frame.midY)
        expect(bar.hitTest(corner) == nil,
               "a horizontal scroller that appears later keeps the clicks on it")
    } else {
        expect(false, "the late scroll view has a bar and a horizontal scroller")
    }
    lateAnchor.detach()
    late.removeFromSuperview()

    second.documentView?.addSubview(anchor)
    anchor.attach()
    expect(bars(in: first).isEmpty && bars(in: second).count == 1, "moving the anchor moves the bar")

    // A drag that is still going when the bar is taken away.
    var ended = false
    let token = NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification,
                                                       object: second, queue: nil) { _ in ended = true }
    defer { NotificationCenter.default.removeObserver(token) }
    if let bar = bars(in: second).first {
        let thumb = container.convert(NSPoint(x: bar.bounds.maxX - 6, y: 20), from: bar)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: thumb, modifierFlags: [], timestamp: 1,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                      clickCount: 1, pressure: 1)
        if let down { bar.mouseDown(with: down) }
    }
    anchor.detach()
    expect(ended, "taking the bar away mid-drag ends the live scroll")
    expect(bars(in: second).isEmpty, "and the bar is gone")
    anchor.attach()
    expect(bars(in: second).isEmpty, "a dismantled anchor never puts a bar back")
}
