import PencilKit
import XCTest
@testable import JetKit
#if os(macOS)
import AppKit
#endif

@MainActor
final class InkZoomTests: XCTestCase {
    private func model() -> InkNoteModel {
        InkNoteModel(url: FileManager.default.temporaryDirectory.appendingPathComponent("zoom-\(UUID().uuidString).ink"))
    }

    func testClosingTheSidebarKeepsTheZoom() {
        let ink = model()
        ink.viewFits(0.7)                     // opened with the sidebar showing
        XCTAssertEqual(ink.currentZoom, 0.7, accuracy: 0.0001)
        ink.viewFits(1.0)                     // sidebar closed: wider view, same zoom, more page
        XCTAssertEqual(ink.currentZoom, 0.7, accuracy: 0.0001)
        ink.viewFits(0.5)                     // narrower than ever: zooms out so the page still fits
        XCTAssertEqual(ink.currentZoom, 0.5, accuracy: 0.0001)
        ink.viewFits(0.7)
        XCTAssertEqual(ink.currentZoom, 0.7, accuracy: 0.0001)
    }

    func testZoomingInPastTheWidthStaysWhenTheViewNarrows() {
        let ink = model()
        ink.viewFits(1.0)
        ink.setZoom(2)
        ink.viewFits(0.7)
        XCTAssertEqual(ink.currentZoom, 2, accuracy: 0.0001)
    }

    func testBitmapBudgetBoundsWideDocumentsAndKeepsNormalScales() throws {
        // Normal tile and page sizes keep their requested scale.
        XCTAssertEqual(InkRenderer.budgetedScale(for: CGSize(width: 1024, height: 1024), scale: 2), 2)
        XCTAssertEqual(InkRenderer.budgetedScale(for: CGSize(width: 1024, height: 1400), scale: 2560 / 1024), 2.5)
        // Elements at x = 0 and x = 1e7 are bounded in pixels, quickly.
        let start = Date()
        let wide = CGRect(x: 0, y: 0, width: 1e7, height: 600)
        let scale = InkRenderer.budgetedScale(for: wide.size, scale: 2)
        let image = try XCTUnwrap(InkRenderer.compose(PKDrawing(), images: [], root: FileManager.default.temporaryDirectory,
                                                      rect: wide, scale: 2, dark: false))
        XCTAssertLessThanOrEqual(CGFloat(image.width * image.height), InkRenderer.maxBitmapPixels)
        XCTAssertLessThanOrEqual(CGFloat(max(image.width, image.height)), InkRenderer.maxBitmapSide)
        XCTAssertGreaterThan(scale, 0)
        let square = CGRect(x: 0, y: 0, width: 1e7, height: 1e7)
        let squareScale = InkRenderer.budgetedScale(for: square.size, scale: 2)
        XCTAssertLessThanOrEqual(square.width * squareScale * square.height * squareScale, InkRenderer.maxBitmapPixels * 1.001)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        // The page lays out a bounded number of tiles however far the content reaches.
        XCTAssertLessThanOrEqual(InkPagesView.maxColumns * InkPagesView.maxRows, 1 << 17)
    }

    func testStepsAndLimits() {
        let ink = model()
        ink.viewFits(1.0)
        ink.zoomIn()
        XCTAssertEqual(ink.currentZoom, 1.1, accuracy: 0.0001)
        ink.zoomOut(); ink.zoomOut()
        XCTAssertEqual(ink.currentZoom, 0.9, accuracy: 0.0001)
        ink.setZoom(0.01)
        XCTAssertEqual(ink.currentZoom, InkNoteModel.zoomLimits.lowerBound, accuracy: 0.0001)
        XCTAssertFalse(ink.canZoomOut)
        ink.zoomToFit()
        XCTAssertEqual(ink.currentZoom, 1.0, accuracy: 0.0001)
    }

    func testPDFRasterRoundsUpInsteadOfSquashingThePage() throws {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        var box = CGRect(x: 0, y: 0, width: 100, height: 73)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        let provider = try XCTUnwrap(CGDataProvider(data: data))
        let document = try XCTUnwrap(CGPDFDocument(provider))
        let pages = try XCTUnwrap(PDFPages(document: document))
        let raster = try XCTUnwrap(pages.render(0, drawing: PKDrawing(), images: [],
                                               root: FileManager.default.temporaryDirectory, scale: 102 / InkDocument.pageWidth))
        XCTAssertEqual(raster.width, 102)
        XCTAssertEqual(raster.height, 75, "The scaled page is 74.46 pixels tall and needs a partial row")
    }

    #if os(macOS)
    func testInkRendererSkipsEscapedAttachmentsAndHandlesOversizedPictures() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = folder.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rect = CGRect(x: 0, y: 0, width: 32, height: 32)
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(rect)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let outside = folder.appendingPathComponent("private.png")
        try png.write(to: outside)
        try png.write(to: root.appendingPathComponent("inside.png"))

        func render(_ images: [InkImage]) throws -> Data {
            let image = try XCTUnwrap(InkRenderer.compose(PKDrawing(), images: images, root: root, rect: rect,
                                                          scale: 1, dark: false))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        }

        let blank = try render([])
        for path in ["../private.png", outside.path] {
            XCTAssertEqual(try render([InkImage(path: path, frame: rect)]), blank)
        }
        XCTAssertNotEqual(try render([InkImage(path: "inside.png", frame: rect)]), blank)
        let huge = InkImage(path: "inside.png", frame: CGRect(x: 0, y: 0, width: 1e297, height: 32))
        _ = try render([huge])
        XCTAssertNil(InkDocument.pageCount(through: huge.frame.maxX, pageHeight: InkDocument.pageWidth))
    }

    func testMacTextEditorKeepsItsLayoutWhenZooming() throws {
        let surface = InkSurfaceView(model: model())
        let text = InkText(text: "Zoom keeps the editor's line breaks.", origin: CGPoint(x: 40, y: 32), width: 160)
        surface.beginTextEditing(text, at: text.origin)
        defer { surface.endTextEditing(commit: false) }
        let editor = try XCTUnwrap(surface.subviews.compactMap { $0 as? NSTextView }.first)
        let originalSize = editor.bounds.size

        surface.configure(scale: 0.5, origin: .zero, tool: .text, swatch: .black,
                          thickness: .medium, dark: false, generation: 0)

        XCTAssertEqual(editor.bounds.size, originalSize)
        XCTAssertEqual(editor.textContainer?.containerSize.width, originalSize.width)
        XCTAssertEqual(editor.frame.width, originalSize.width * 0.5)
        XCTAssertEqual(editor.frame.height, originalSize.height * 0.5)
        XCTAssertEqual((editor.typingAttributes[.font] as? NSFont)?.pointSize, InkText.fontSize)
    }
    #endif
}

final class InkCanvasGeometryTests: XCTestCase {
    func testHostileCoordinatesGiveBoundedContentSize() {
        for value in [1e7, 1e15, Double.infinity, Double.nan] {
            let size = InkCanvasGeometry.contentSize(pageWidth: CGFloat(value), pageHeight: CGFloat(value), zoom: 2)
            XCTAssertTrue(size.width.isFinite && size.height.isFinite)
            XCTAssertLessThanOrEqual(size.width, InkCanvasGeometry.maxPageWidth * 2)
            XCTAssertLessThanOrEqual(size.height, InkCanvasGeometry.maxPageHeight * 2)
        }
    }

    func testNormalSizesAreUnchanged() {
        let size = InkCanvasGeometry.contentSize(pageWidth: 1024, pageHeight: 5000, zoom: 0.75)
        XCTAssertEqual(size.width, 768, accuracy: 0.001)
        XCTAssertEqual(size.height, 3750, accuracy: 0.001)
        XCTAssertEqual(InkCanvasGeometry.clampedPageHeight(5000), 5000)
    }

    func testLineIndexDoesNotTrap() {
        for value in [1e7, 1e15, 1e300, -1e15, Double.infinity, -Double.infinity, Double.nan] {
            let index = InkCanvasGeometry.firstLineIndex(offset: CGFloat(value), step: 28)
            XCTAssertGreaterThanOrEqual(index, 1)
        }
        XCTAssertEqual(InkCanvasGeometry.firstLineIndex(offset: 0, step: 28), 1)
        XCTAssertEqual(InkCanvasGeometry.firstLineIndex(offset: 280, step: 28), 10)
        XCTAssertEqual(InkCanvasGeometry.firstLineIndex(offset: 281, step: 28), 11)
        XCTAssertEqual(InkCanvasGeometry.firstLineIndex(offset: 10, step: .nan), 1)
    }
}
