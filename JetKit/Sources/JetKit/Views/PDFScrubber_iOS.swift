#if os(iOS)
import UIKit

/// A slim draggable scroll bar along a PDF's right edge, with a page number bubble while it is dragged.
/// UIKit's own scroll indicator can't be dragged, so on a long PDF this is the quick way down.
/// It only takes touches that land on its thumb (and never the Pencil), so everything else reaches the page.
final class PDFScrubberView: UIView {
    /// Told the thumb's new place while it is dragged: 0 at the top of the PDF, 1 at the bottom.
    var onScrub: ((CGFloat) -> Void)?
    private let thumb = UIView()
    private let bubble = UILabel()
    private var progress: CGFloat = 0
    private var dragging = false
    private var fade: Task<Void, Never>?

    private static let thumbSize = CGSize(width: 5, height: 56)
    /// The touch target around the thumb, wider and taller than it looks.
    private static let grab: CGFloat = 36

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        thumb.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        thumb.layer.cornerRadius = Self.thumbSize.width / 2
        thumb.alpha = 0.5
        thumb.isUserInteractionEnabled = false
        addSubview(thumb)
        bubble.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        bubble.textColor = .white
        bubble.textAlignment = .center
        bubble.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        bubble.layer.cornerRadius = 10
        bubble.clipsToBounds = true
        bubble.alpha = 0
        addSubview(bubble)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.allowedTouchTypes = [UITouch.TouchType.direct, .indirectPointer].map { NSNumber(value: $0.rawValue) }
        addGestureRecognizer(pan)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Where the thumb goes: `progress` (0...1) down the PDF, and the page shown in the bubble.
    func update(progress: CGFloat, page: Int, of count: Int, scrollable: Bool) {
        isHidden = !scrollable
        guard !dragging else { return }
        self.progress = min(max(progress, 0), 1)
        bubble.text = "\(page) / \(count)"
        setNeedsLayout()
        thumb.alpha = 1
        fade?.cancel()
        fade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            UIView.animate(withDuration: 0.3) { self?.thumb.alpha = 0.5 }
        }
    }

    private var track: CGRect {
        let top = safeAreaInsets.top + 8, bottom = safeAreaInsets.bottom + 8
        return CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top - bottom))
    }

    private var thumbFrame: CGRect {
        let track = track
        let y = track.minY + progress * max(0, track.height - Self.thumbSize.height)
        return CGRect(x: bounds.width - Self.thumbSize.width - 4, y: y, width: Self.thumbSize.width, height: Self.thumbSize.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let frame = thumbFrame
        thumb.frame = frame
        thumb.transform = dragging ? CGAffineTransform(scaleX: 1.6, y: 1) : .identity
        let size = bubble.sizeThatFits(CGSize(width: 200, height: 40))
        let width = size.width + 20, height = size.height + 10
        bubble.frame = CGRect(x: frame.minX - width - 12, y: frame.midY - height / 2, width: width, height: height)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, !(event?.allTouches?.contains { $0.type == .pencil } ?? false) else { return nil }
        let area = thumbFrame.insetBy(dx: -Self.grab, dy: -8).intersection(bounds)
        return area.contains(point) || dragging ? self : nil
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let track = track
        let travel = max(1, track.height - Self.thumbSize.height)
        switch pan.state {
        case .began, .changed:
            if !dragging {
                dragging = true
                fade?.cancel()
                UIView.animate(withDuration: 0.15) { self.bubble.alpha = 1; self.thumb.alpha = 1 }
            }
            progress = min(max((pan.location(in: self).y - track.minY - Self.thumbSize.height / 2) / travel, 0), 1)
            setNeedsLayout()
            layoutIfNeeded()
            onScrub?(progress)
        default:
            dragging = false
            UIView.animate(withDuration: 0.25) {
                self.bubble.alpha = 0
                self.thumb.alpha = 0.5
                self.layoutIfNeeded()
            }
            setNeedsLayout()
        }
    }

    /// Sets the bubble's page while dragging (the thumb is already where the finger is).
    func showPage(_ page: Int, of count: Int) {
        guard dragging else { return }
        bubble.text = "\(page) / \(count)"
        setNeedsLayout()
    }
}
#endif
