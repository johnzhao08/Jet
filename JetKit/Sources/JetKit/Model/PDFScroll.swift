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
        let epoch = pdfScrollEpoch
        return PDFScrollMemory(offset: pdfScroll[path] ?? 0, save: { [weak self] offset in
            // A rename, move or delete since this was made means `path` is no longer the PDF's place.
            guard let self, self.canSavePDFScroll(path, since: epoch) else { return }
            self.setPDFScroll(offset, for: path)
        })
    }
}
