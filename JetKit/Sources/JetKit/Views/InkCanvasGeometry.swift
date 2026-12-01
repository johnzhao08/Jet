import CoreGraphics

/// Pure geometry for the iPad ink canvas, kept free of UIKit so it can be tested anywhere. A hostile or
/// corrupted note can hold huge or non-finite coordinates; these bound everything before it reaches a
/// frame, a content size or an Int conversion. The same limits as the shared `InkPagesView`.
enum InkCanvasGeometry {
    static let maxPageWidth = CGFloat(InkPagesView.maxColumns) * InkDocument.pageWidth
    static let maxPageHeight = CGFloat(InkPagesView.maxRows) * InkDocument.pageWidth

    /// `value` if finite, else `fallback`.
    static func finite(_ value: CGFloat, or fallback: CGFloat = 0) -> CGFloat {
        value.isFinite ? value : fallback
    }

    /// The page height in page points, never above `maxPageHeight`; non-finite values count as 0.
    static func clampedPageHeight(_ height: CGFloat) -> CGFloat {
        min(max(finite(height), 0), maxPageHeight)
    }

    /// The page width in page points, never above `maxPageWidth`; non-finite values count as 0.
    static func clampedPageWidth(_ width: CGFloat) -> CGFloat {
        min(max(finite(width), 0), maxPageWidth)
    }

    /// The scroll content size for a page at `zoom`, always finite and bounded.
    static func contentSize(pageWidth: CGFloat, pageHeight: CGFloat, zoom: CGFloat) -> CGSize {
        let z = zoom.isFinite && zoom > 0 ? zoom : 1
        return CGSize(width: clampedPageWidth(pageWidth) * z, height: clampedPageHeight(pageHeight) * z)
    }

    /// The index of the first paper line at or past `offset`, at least 1. Out-of-range offsets clamp
    /// before the Int conversion (which would trap); a non-finite offset or step gives 1.
    static func firstLineIndex(offset: CGFloat, step: CGFloat) -> Int {
        guard offset.isFinite, step.isFinite, step > 0 else { return 1 }
        let index = (offset / step).rounded(.up)
        guard index.isFinite else { return 1 }
        return Int(min(max(index, 1), 1e9))
    }
}
