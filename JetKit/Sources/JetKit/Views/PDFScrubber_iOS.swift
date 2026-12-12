#if os(iOS)
import UIKit

/// A slim draggable scroll bar along a PDF's right edge, with a page number bubble while it is dragged.
/// UIKit's own scroll indicator can't be dragged, so on a long PDF this is the quick way down.
/// The view itself takes no touches. Its `pan` recognizer goes on the controller's view and only takes a
/// finger that lands on the thumb, so the Pencil and everything else keep their usual targets.
final class PDFScrubberView: UIView, UIGestureRecognizerDelegate {
    /// Told the thumb's new place while it is dragged: 0 at the top of the PDF, 1 at the bottom.
    var onScrub: ((CGFloat) -> Void)?
    /// Told when a drag ends or is cancelled.
    var onScrubEnd: (() -> Void)?
    /// VoiceOver's increment (1) and decrement (-1): one page.
    var onStep: ((Int) -> Void)?
    private(set) lazy var pan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        return pan
    }()
    private let thumb = ThumbView()
    private let bubble = UILabel()
    private var progress: CGFloat = 0
    private var dragStart: CGFloat = 0
    private var dragging = false
    private var fade: Task<Void, Never>?

    private static let thumbSize = CGSize(width: 5, height: 56)
    /// The touch target around the thumb, wider and taller than it looks.
    private static let grab: CGFloat = 36

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isUserInteractionEnabled = false
        thumb.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        thumb.layer.cornerRadius = Self.thumbSize.width / 2
        thumb.alpha = 0.5
        thumb.isAccessibilityElement = true
        thumb.accessibilityLabel = "Page scroll bar"
        thumb.accessibilityTraits = .adjustable
        thumb.onStep = { [weak self] in self?.onStep?($0) }
        addSubview(thumb)
        bubble.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        bubble.textColor = .white
        bubble.textAlignment = .center
        bubble.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        bubble.layer.cornerRadius = 10
        bubble.clipsToBounds = true
        bubble.alpha = 0
        addSubview(bubble)
        accessibilityElements = [thumb]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Where the thumb goes: `progress` (0...1) down the PDF, and the page shown in the bubble.
    func update(progress: CGFloat, page: Int, of count: Int, scrollable: Bool) {
        isHidden = !scrollable
        guard !dragging else { return }
        self.progress = min(max(progress, 0), 1)
        bubble.text = "\(page) / \(count)"
        thumb.accessibilityValue = "Page \(page) of \(count)"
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
        thumb.transform = .identity
        thumb.frame = frame
        thumb.transform = dragging ? CGAffineTransform(scaleX: 1.6, y: 1) : .identity
        let size = bubble.sizeThatFits(CGSize(width: 200, height: 40))
        let width = size.width + 20, height = size.height + 10
        bubble.frame = CGRect(x: frame.minX - width - 12, y: frame.midY - height / 2, width: width, height: height)
    }

    // MARK: Dragging

    /// Only a finger on the thumb, so the Pencil and touches elsewhere never reach this recognizer.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard !isHidden, touch.type == .direct else { return false }
        return thumbFrame.insetBy(dx: -Self.grab, dy: -8).contains(touch.location(in: self))
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let travel = max(1, track.height - Self.thumbSize.height)
        switch pan.state {
        case .began:
            dragging = true
            dragStart = progress
            fade?.cancel()
            UIView.animate(withDuration: 0.15) { self.bubble.alpha = 1; self.thumb.alpha = 1 }
            fallthrough
        case .changed:
            // Relative to where the thumb was grabbed, so grabbing it off-center doesn't jump.
            progress = min(max(dragStart + pan.translation(in: self).y / travel, 0), 1)
            setNeedsLayout()
            layoutIfNeeded()
            onScrub?(progress)
        case .ended, .cancelled, .failed:
            dragging = false
            UIView.animate(withDuration: 0.25) {
                self.bubble.alpha = 0
                self.thumb.alpha = 0.5
                self.layoutIfNeeded()
            }
            setNeedsLayout()
            onScrubEnd?()
        default:
            break
        }
    }

    /// Sets the bubble's page while dragging (the thumb is already where the finger is).
    func showPage(_ page: Int, of count: Int) {
        guard dragging else { return }
        bubble.text = "\(page) / \(count)"
        setNeedsLayout()
    }
}

/// The thumb, which VoiceOver can adjust a page at a time.
private final class ThumbView: UIView {
    var onStep: ((Int) -> Void)?
    override func accessibilityIncrement() { onStep?(1) }
    override func accessibilityDecrement() { onStep?(-1) }
}
#endif
