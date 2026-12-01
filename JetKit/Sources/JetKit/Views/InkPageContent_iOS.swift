#if os(iOS)
import UIKit
import os

/// What sits on the page under the ink: pictures, typed text (and a PDF's pages). It lives inside the canvas's
/// scroll view, in page points, scaled with the zoom, so it scrolls and zooms exactly with the ink.
final class PageContentView: UIView {
    private let root: URL
    private var imageViews: [String: UIImageView] = [:]
    private var loadedPaths: [String: String] = [:]
    private var textViews: [String: InkTextView] = [:]

    init(root: URL) {
        self.root = root
        super.init(frame: .zero)
        layer.anchorPoint = .zero
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Sizes the layer to the page (in page points) and scales it to the canvas's zoom.
    func layout(pageSize: CGSize, zoom: CGFloat) {
        bounds = CGRect(origin: .zero, size: pageSize)
        layer.position = .zero
        transform = CGAffineTransform(scaleX: zoom, y: zoom)
    }

    /// Typed text, over the pictures. `hiding` is the one open in an editor, which shows it instead.
    func setTexts(_ texts: [InkText], hiding hiddenID: String?) {
        let ids = Set(texts.map(\.id))
        for (id, view) in textViews where !ids.contains(id) {
            view.removeFromSuperview()
            textViews[id] = nil
        }
        for text in texts {
            let view = textViews[text.id] ?? makeTextView(for: text.id)
            if view.text != text { view.text = text }
            view.frame = text.frame
            view.isHidden = text.id == hiddenID
            bringSubviewToFront(view)
        }
    }

    func frame(ofText id: String) -> CGRect? { textViews[id]?.frame }

    /// Shows one text moved (and rewrapped) without touching the rest, for live dragging.
    func showMoved(_ text: InkText) {
        guard let view = textViews[text.id] else { return }
        view.text = text
        view.frame = text.frame
    }

    private func makeTextView(for id: String) -> InkTextView {
        let view = InkTextView()
        addSubview(view)
        textViews[id] = view
        return view
    }

    /// A PDF's pages, behind everything else. Each page draws itself in tiles, sharp at any zoom.
    func setPDF(_ pdf: PDFPages) {
        for index in pdf.frames.indices {
            guard let page = pdf.page(index) else { continue }
            let view = PDFPageView(page: page)
            view.frame = pdf.frames[index]
            insertSubview(view, at: index)
        }
    }

    func setImages(_ images: [InkImage]) {
        let ids = Set(images.map(\.id))
        for (id, view) in imageViews where !ids.contains(id) {
            view.removeFromSuperview()
            imageViews[id] = nil
            loadedPaths[id] = nil
        }
        for image in images {
            let view = imageViews[image.id] ?? makeImageView(for: image.id)
            view.frame = image.frame
            bringSubviewToFront(view)
            if loadedPaths[image.id] != image.path {
                loadedPaths[image.id] = image.path
                load(image.path, id: image.id, into: view)
            }
        }
        // Text stays over the pictures.
        for view in textViews.values { bringSubviewToFront(view) }
    }

    func frame(ofImage id: String) -> CGRect? { imageViews[id]?.frame }

    /// Moves one picture without rebuilding the rest, for live dragging.
    func setFrame(_ frame: CGRect, ofImage id: String) {
        imageViews[id]?.frame = frame
    }

    private func makeImageView(for id: String) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.backgroundColor = .secondarySystemFill
        view.tintColor = .tertiaryLabel
        addSubview(view)
        imageViews[id] = view
        return view
    }

    private func load(_ path: String, id: String, into view: UIImageView) {
        view.image = nil
        let url = try? root.vaultFile(path, allowInternalSymlinks: true)
        view.isHidden = url == nil
        guard let url else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let image = ImageFiles.cgImage(at: url, maxPixels: 2400)
            DispatchQueue.main.async {
                guard self.loadedPaths[id] == path, self.imageViews[id] === view else { return }
                if let image {
                    view.image = UIImage(cgImage: image)
                    view.backgroundColor = .clear
                    view.contentMode = .scaleAspectFill
                } else {
                    // The file is gone (or not synced yet): a placeholder keeps the picture's place.
                    view.image = UIImage(systemName: "photo")
                    view.contentMode = .center
                    view.backgroundColor = .secondarySystemFill
                }
            }
        }
    }
}

/// One piece of typed text on the page, drawn with `InkTextLayout` like every other rendering of it.
/// It draws in tiles, like a PDF page: sharp at any zoom, with no backing store bigger than the screen
/// needs and no redrawing while a pinch is under way.
final class InkTextView: UIView {
    override class var layerClass: AnyClass { InkTextTiledLayer.self }

    /// What the tiles draw, read on CATiledLayer's background threads.
    private let content = OSAllocatedUnfairLock(initialState: (text: InkText(text: "", origin: .zero, width: InkText.minimumWidth),
                                                               color: InkTextLayout.color(dark: false)))

    var text: InkText {
        get { content.withLock { $0.text } }
        set {
            let changed = content.withLock { state -> Bool in
                guard state.text != newValue else { return false }
                // Moving it alone needs no redraw: tiles are drawn relative to the view.
                let redraw = state.text.text != newValue.text || state.text.width != newValue.width
                state.text = newValue
                return redraw
            }
            if changed { setNeedsDisplay() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        let tiled = layer as! CATiledLayer
        tiled.levelsOfDetail = 4
        tiled.levelsOfDetailBias = 4
        tiled.tileSize = CGSize(width: 512, height: 512)
        refreshColor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: InkTextView, _: UITraitCollection) in
            view.refreshColor()
            view.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func refreshColor() {
        let color = UIColor.label.resolvedColor(with: traitCollection).cgColor
        content.withLock { $0.color = color }
    }

    // CATiledLayer calls this on background threads, one tile at a time.
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let (text, color) = content.withLock { ($0.text, $0.color) }
        context.translateBy(x: -CGFloat(text.x), y: -CGFloat(text.y))
        InkTextLayout.draw(text, in: context, color: color)
    }
}

/// A tiled layer that shows new tiles at once, so edited text doesn't fade in.
final class InkTextTiledLayer: CATiledLayer {
    override class func fadeDuration() -> CFTimeInterval { 0 }
}

/// One PDF page, drawn on demand in tiles (at a finer level of detail as you zoom in).
final class PDFPageView: UIView {
    override class var layerClass: AnyClass { CATiledLayer.self }
    private let page: CGPDFPage

    init(page: CGPDFPage) {
        self.page = page
        super.init(frame: .zero)
        backgroundColor = .white
        isUserInteractionEnabled = false
        let tiled = layer as! CATiledLayer
        tiled.levelsOfDetail = 4
        tiled.levelsOfDetailBias = 4
        tiled.tileSize = CGSize(width: 512, height: 512)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(rect: bounds).cgPath
    }

    // CATiledLayer calls this on background threads, one tile at a time.
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor(UIColor.white.cgColor)
        context.fill(rect)
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        PDFPages.draw(page, in: context, rect: CGRect(origin: .zero, size: bounds.size))
    }
}

/// The selected picture's outline, resize handle and Delete/Done buttons, over the canvas.
/// Only its own parts take touches; everywhere else falls through to the page.
final class ImageSelectionOverlay: UIView {
    let box = UIView()
    let handle = UIView()
    let toolbar = UIStackView()
    var onDelete: () -> Void = {}
    var onDone: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        box.layer.borderColor = UIColor.tintColor.cgColor
        box.layer.borderWidth = 2
        box.backgroundColor = UIColor.tintColor.withAlphaComponent(0.06)
        addSubview(box)

        handle.backgroundColor = .tintColor
        handle.layer.cornerRadius = 11
        handle.layer.borderColor = UIColor.white.cgColor
        handle.layer.borderWidth = 2
        addSubview(handle)

        toolbar.axis = .horizontal
        toolbar.spacing = 2
        toolbar.backgroundColor = .secondarySystemBackground
        toolbar.layer.cornerRadius = 10
        toolbar.layer.shadowColor = UIColor.black.cgColor
        toolbar.layer.shadowOpacity = 0.15
        toolbar.layer.shadowRadius = 6
        toolbar.layer.shadowOffset = CGSize(width: 0, height: 2)
        toolbar.isLayoutMarginsRelativeArrangement = true
        toolbar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6)
        toolbar.addArrangedSubview(button("Delete", systemImage: "trash", color: .systemRed) { [weak self] in self?.onDelete() })
        toolbar.addArrangedSubview(button("Done", systemImage: "checkmark", color: .tintColor) { [weak self] in self?.onDone() })
        addSubview(toolbar)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func button(_ title: String, systemImage: String, color: UIColor, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: systemImage)
        configuration.title = title
        configuration.imagePadding = 5
        configuration.baseForegroundColor = color
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        return UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
    }

    /// Places the outline at `rect` (view points).
    func show(_ rect: CGRect) {
        isHidden = false
        box.frame = rect
        handle.frame = CGRect(x: rect.maxX - 11, y: rect.maxY - 11, width: 22, height: 22)
        let size = toolbar.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        var y = rect.minY - size.height - 10
        if y < safeAreaInsets.top + 4 { y = min(rect.maxY + 14, bounds.height - size.height - 8) }
        let x = min(max(rect.midX - size.width / 2, 8), bounds.width - size.width - 8)
        toolbar.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    func hide() { isHidden = true }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden else { return nil }
        if handle.frame.insetBy(dx: -12, dy: -12).contains(point) { return handle }
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}
#endif
