#if DEBUG
import CoreGraphics
import Foundation
import PencilKit

/// Debug-only fixture for the PDF zoom UI test (JET_UI_TEST_PDF_PAGES): a PDF whose pages each carry a red
/// landmark rectangle, and a sidecar with a blue cross of ink centred on every landmark, so a screenshot can
/// show whether ink and page stay together.
enum UITestPDFSeed {
    static let landmark = CGRect(x: 206, y: 300, width: 200, height: 120)   // PDF points, origin bottom-left

    static func write(pageCount: Int, to root: URL) {
        let pdfURL = root.appendingPathComponent("Pages.pdf")
        guard !FileManager.default.fileExists(atPath: pdfURL.path) else { return }
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdf = CGContext(pdfURL as CFURL, mediaBox: &page, nil) else { return }
        for _ in 0..<pageCount {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            pdf.fill(landmark)
            pdf.endPDFPage()
        }
        pdf.closePDF()

        // The same landmark in page points: pages are scaled to the handwriting page width and stacked.
        let k = InkDocument.pageWidth / page.width
        let pageHeight = page.height * k
        var strokes: [PKStroke] = []
        let ink = PKInk(.pen, color: UIColorProxy.blue)
        func line(from a: CGPoint, to b: CGPoint) -> PKStroke {
            let steps = max(2, Int(hypot(b.x - a.x, b.y - a.y) / 8))
            let points = (0...steps).map { index -> PKStrokePoint in
                let t = CGFloat(index) / CGFloat(steps)
                return PKStrokePoint(location: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t),
                                     timeOffset: TimeInterval(index) * 0.01, size: CGSize(width: 6, height: 6),
                                     opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: ink, path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 0)))
        }
        for index in 0..<pageCount {
            let top = PDFPages.gap + CGFloat(index) * (pageHeight + PDFPages.gap)
            let rect = CGRect(x: landmark.minX * k, y: top + (page.height - landmark.maxY) * k,
                              width: landmark.width * k, height: landmark.height * k)
            strokes.append(line(from: CGPoint(x: rect.minX - 40, y: rect.midY), to: CGPoint(x: rect.maxX + 40, y: rect.midY)))
            strokes.append(line(from: CGPoint(x: rect.midX, y: rect.minY - 40), to: CGPoint(x: rect.midX, y: rect.maxY + 40)))
        }
        let document = InkDocument(drawing: PKDrawing(strokes: strokes).dataRepresentation())
        try? document.encoded().write(to: root.appendingPathComponent(".Pages.pdf.ink"))
    }
}

#if canImport(UIKit)
import UIKit
private enum UIColorProxy { static let blue = UIColor(red: 0, green: 0, blue: 1, alpha: 1) }
#else
import AppKit
private enum UIColorProxy { static let blue = NSColor(red: 0, green: 0, blue: 1, alpha: 1) }
#endif
#endif
