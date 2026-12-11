import CoreGraphics
import Foundation

/// Where a PDF was last scrolled to, kept on this device only (never in the vault, so it doesn't sync),
/// as page points from the top so it holds at any zoom or window width.
struct PDFScrollMemory {
    var offset: CGFloat
    var save: (CGFloat) -> Void
}

extension VaultSession {
    /// The memory for the PDF or image at `path`.
    func scrollMemory(for path: String) -> PDFScrollMemory {
        PDFScrollMemory(offset: pdfScroll[path] ?? 0, save: { [weak self] in self?.setPDFScroll($0, for: path) })
    }
}
