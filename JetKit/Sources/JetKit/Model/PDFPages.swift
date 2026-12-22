import Foundation
import CoreGraphics
import ImageIO
import PencilKit
import PDFKit

/// A PDF laid out for annotating: its pages stacked top to bottom, each scaled to the handwriting
/// page width (`InkDocument.pageWidth`), so ink drawn over it is stored in the same page points as
/// a handwritten note. The ink lives next to the PDF in a hidden `.Name.pdf.ink`; the PDF itself is
/// never changed.
public final class PDFPages: @unchecked Sendable {
    public static let gap: CGFloat = 24

    public let url: URL?
    let sourceData: Data?
    private let pdfKit: PDFKitSnapshot
    private let pageTransforms: [CGAffineTransform?]
    public let document: CGPDFDocument
    /// Each page's place, in page points.
    public let frames: [CGRect]
    public let height: CGFloat

    public convenience init?(url: URL, isCancelled: () -> Bool = { false }) {
        guard !isCancelled(),
              let data = try? Data(contentsOf: url),
              !isCancelled(),
              let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider) else { return nil }
        self.init(document: document, url: url, data: data, isCancelled: isCancelled)
    }

    /// An image file as a single page, so pictures and ink can go on top of it the way they do on a PDF,
    /// kept in the same hidden `.Name.png.ink`. The image is wrapped in a PDF in memory; the file is
    /// never changed.
    public convenience init?(imageAt url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,   // upright, as photos are shown
                  kCGImageSourceThumbnailMaxPixelSize: 8192,
              ] as CFDictionary)
        else { return nil }
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        context.interpolationQuality = .high
        context.draw(image, in: box)
        context.endPDFPage()
        context.closePDF()
        guard let provider = CGDataProvider(data: data), let document = CGPDFDocument(provider) else { return nil }
        self.init(document: document)
    }

    init?(document: CGPDFDocument, url: URL? = nil, data: Data? = nil, isCancelled: () -> Bool = { false }) {
        guard document.numberOfPages > 0, !document.isEncrypted || document.isUnlocked else { return nil }
        self.url = url
        sourceData = data
        pdfKit = PDFKitSnapshot(data: data)
        self.document = document
        var frames: [CGRect] = []
        var transforms: [CGAffineTransform?] = []
        var y = Self.gap
        for number in 1...document.numberOfPages {
            guard !isCancelled() else { return nil }
            let page = document.page(at: number)
            let size = page.map(Self.displaySize) ?? CGSize(width: 612, height: 792)
            let height = InkDocument.pageWidth * size.height / max(size.width, 1)
            let frame = CGRect(x: 0, y: y, width: InkDocument.pageWidth, height: height)
            frames.append(frame)
            let rect = CGRect(origin: .zero, size: frame.size)
            let flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: frame.minX, ty: frame.maxY)
            transforms.append(page.flatMap { Self.drawingTransform($0, in: rect)?.concatenating(flip) })
            y += height + Self.gap
        }
        self.frames = frames
        pageTransforms = transforms
        height = y
    }

    public var count: Int { frames.count }

    /// Page `index` (0-based).
    public func page(_ index: Int) -> CGPDFPage? { document.page(at: index + 1) }

    /// The page's size as displayed (its crop box, turned by its rotation), in PDF points.
    public static func displaySize(of page: CGPDFPage) -> CGSize {
        let box = page.getBoxRect(.cropBox)
        let rotation = ((page.rotationAngle % 360) + 360) % 360
        return rotation == 90 || rotation == 270 ? CGSize(width: box.height, height: box.width) : box.size
    }

    func firstPage(endingAfter y: CGFloat) -> Int {
        var lower = 0
        var upper = count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if frames[middle].maxY <= y {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    func linkDestinationY(page index: Int, y: CGFloat?, viewportTop: CGFloat, viewportHeight: CGFloat) -> CGFloat? {
        guard frames.indices.contains(index) else { return nil }
        if let y { return y }
        let current = frames[min(firstPage(endingAfter: viewportTop), count - 1)]
        let target = frames[index]
        let offset = min(max(viewportTop - current.minY, 0), current.height)
        return target.minY + min(offset, max(0, target.height - viewportHeight))
    }

    /// Maps PDF page coordinates into the stacked pages, with y pointing down.
    func pageTransform(_ index: Int) -> CGAffineTransform? {
        pageTransforms.indices.contains(index) ? pageTransforms[index] : nil
    }

    /// Runs on the snapshot's serial queue. Use the document and its PDFKit objects only inside the callback.
    func withDocument(_ body: @escaping @Sendable (PDFDocument?) -> Void) {
        pdfKit.withDocument(body)
    }

    private static func drawingTransform(_ page: CGPDFPage, in rect: CGRect) -> CGAffineTransform? {
        let box = page.getBoxRect(.cropBox)
        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let size = displaySize(of: page)
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(rect.width / size.width, rect.height / size.height)
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.maxY - size.height * scale)
            .scaledBy(x: scale, y: scale)
        switch rotation {
        case 90:
            transform = transform.translatedBy(x: 0, y: box.width).rotated(by: -.pi / 2)
        case 180:
            transform = transform.translatedBy(x: box.width, y: box.height).rotated(by: .pi)
        case 270:
            transform = transform.translatedBy(x: box.height, y: 0).rotated(by: .pi / 2)
        default:
            break
        }
        return transform.translatedBy(x: -box.minX, y: -box.minY)
    }

    /// Fits `page` at the top left of `rect` in a context with y pointing up.
    public static func draw(_ page: CGPDFPage, in context: CGContext, rect: CGRect) {
        guard let transform = drawingTransform(page, in: rect) else { return }
        let box = page.getBoxRect(.cropBox)
        context.saveGState()
        context.concatenate(transform)
        context.clip(to: box)
        context.interpolationQuality = .high
        context.drawPDFPage(page)
        context.restoreGState()
    }

    /// Page `index` with its annotations (pictures, then ink in light-mode colours), as a bitmap
    /// `scale` pixels per page point, on white.
    public func render(_ index: Int, drawing: PKDrawing, images: [InkImage], root: URL, scale: CGFloat) -> CGImage? {
        guard frames.indices.contains(index), let page = page(index) else { return nil }
        let frame = frames[index]
        let width = max(1, Int((frame.width * scale).rounded()))
        let pixelScale = CGFloat(width) / frame.width
        let height = max(1, Int((frame.height * pixelScale).rounded(.up)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(full)
        Self.draw(page, in: context, rect: full)
        if hasAnnotations(on: index, drawing: drawing, images: images),
           let overlay = InkRenderer.compose(drawing, images: images, root: root, rect: frame, scale: pixelScale, dark: false) {
            context.draw(overlay, in: CGRect(x: 0, y: height - overlay.height, width: overlay.width, height: overlay.height))
        }
        return context.makeImage()
    }

    /// The page at, or nearest to, page height `y`.
    func frame(nearest y: CGFloat) -> CGRect? {
        func distance(_ frame: CGRect) -> CGFloat { max(frame.minY - y, y - frame.maxY, 0) }
        return frames.min { distance($0) < distance($1) }
    }

    func hasAnnotations(on index: Int, drawing: PKDrawing, images: [InkImage]) -> Bool {
        let frame = frames[index]
        return drawing.strokes.contains { $0.renderBounds.intersects(frame) } || images.contains { $0.frame.intersects(frame) }
    }

    /// The PDF with its annotations drawn on: pages stay vector, the ink goes on top as an image.
    public func annotatedPDF(drawing: PKDrawing, images: [InkImage], root: URL) -> Data? {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { return nil }
        for index in frames.indices {
            guard let page = page(index) else { continue }
            var box = CGRect(origin: .zero, size: Self.displaySize(of: page))
            context.beginPage(mediaBox: &box)
            Self.draw(page, in: context, rect: box)
            if hasAnnotations(on: index, drawing: drawing, images: images) {
                // About 300 dpi on a letter-sized page.
                let scale = 2560 / InkDocument.pageWidth
                if let overlay = InkRenderer.compose(drawing, images: images, root: root, rect: frames[index], scale: scale, dark: false) {
                    let pointsPerPixel = box.width / (InkDocument.pageWidth * scale)
                    let height = CGFloat(overlay.height) * pointsPerPixel
                    context.saveGState()
                    context.clip(to: box)
                    context.draw(overlay, in: CGRect(x: box.minX, y: box.maxY - height,
                                                     width: CGFloat(overlay.width) * pointsPerPixel, height: height))
                    context.restoreGState()
                }
            }
            context.endPage()
        }
        context.closePDF()
        return output as Data
    }
}

/// The queue owns the PDFKit document for this snapshot, including its lazy initialization.
private final class PDFKitSnapshot: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Jet.PDFKitSnapshot", qos: .userInitiated)
    private let data: Data?
    private lazy var document = data.flatMap { PDFDocument(data: $0) }

    init(data: Data?) {
        self.data = data
    }

    func withDocument(_ body: @escaping @Sendable (PDFDocument?) -> Void) {
        queue.async { body(self.document) }
    }
}

extension VaultSession {
    /// Where a PDF's (or an image file's) annotations are kept: a hidden `.Name.pdf.ink` beside it.
    public nonisolated static func annotationsPath(for path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let name = "." + (path as NSString).lastPathComponent + ".ink"
        return folder.isEmpty ? name : folder + "/" + name
    }

    /// For a path made by `annotationsPath(for:)`, the PDF (or image) it annotates; nil for any other path.
    nonisolated static func annotatedDocumentPath(for path: String) -> String? {
        guard visibleAnnotationsPath(for: path) != nil else { return nil }
        let name = (path as NSString).lastPathComponent
        let original = String(name.dropFirst().dropLast(4))
        let folder = (path as NSString).deletingLastPathComponent
        return folder.isEmpty ? original : folder + "/" + original
    }

    /// For a path made by `annotationsPath(for:)`, the visible `Name.ink` beside it (annotations of
    /// `Name.pdf`), where a stranded copy of them can be written; nil for any other path.
    nonisolated static func visibleAnnotationsPath(for path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(".ink"), name.count > 5 else { return nil }
        let original = String(name.dropFirst().dropLast(4))
        guard !original.hasPrefix("."), !(original as NSString).pathExtension.isEmpty else { return nil }
        let visible = (original as NSString).deletingPathExtension + ".ink"
        let folder = (path as NSString).deletingLastPathComponent
        return folder.isEmpty ? visible : folder + "/" + visible
    }
}
