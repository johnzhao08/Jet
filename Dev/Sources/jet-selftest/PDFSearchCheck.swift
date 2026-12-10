import AppKit
import CoreText
import PDFKit
@testable import JetKit

@MainActor
func checkPDFSearch(work: URL) throws {
    print("13b. PDF find")
    let data = NSMutableData()
    var media = CGRect(x: 0, y: 0, width: 400, height: 500)
    guard let consumer = CGDataConsumer(data: data),
          let context = CGContext(consumer: consumer, mediaBox: &media, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }

    func text(_ string: String, x: CGFloat, y: CGFloat) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: string, attributes: [.font: NSFont.systemFont(ofSize: 20)]
        ))
        context.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, context)
    }

    context.beginPDFPage(nil)
    text("Café", x: 70, y: 370)
    text("CAFÉ", x: 160, y: 260)
    context.endPDFPage()
    context.beginPDFPage(nil)
    text("cafe", x: 120, y: 190)
    context.endPDFPage()
    context.closePDF()

    guard let document = PDFDocument(data: data as Data), let rotated = document.page(at: 1) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    rotated.rotation = 90
    let url = work.appendingPathComponent("Find.pdf")
    guard document.write(to: url), let pages = PDFPages(url: url) else {
        throw CocoaError(.fileReadCorruptFile)
    }

    let search = PDFSearch()
    func waitForSearch() {
        let deadline = Date().addingTimeInterval(5)
        while search.searching, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        expect(!search.searching, "PDF search finishes")
    }

    let replacementURL = work.appendingPathComponent("Replacement.pdf")
    guard let replacement = CGContext(replacementURL as CFURL, mediaBox: &media, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    for _ in 0..<pages.count {
        replacement.beginPDFPage(nil)
        replacement.endPDFPage()
    }
    replacement.closePDF()
    try Data(contentsOf: replacementURL).write(to: url, options: .atomic)
    guard let newPages = PDFPages(url: url), newPages.count == pages.count else {
        throw CocoaError(.fileReadCorruptFile)
    }

    search.start("cafe", in: pages)
    waitForSearch()
    expect(search.results.count == 3, "PDF find ignores case and accents in the displayed snapshot after disk replacement")
    let rects = pages.frames.indices.flatMap { search.results.byPage[$0]?.rects ?? [] }.compactMap(\.first)
    let scale = pages.frames[0].width / media.width
    let rotatedScale = pages.frames[1].width / media.height
    let expected = [
        CGPoint(x: 72 * scale, y: pages.frames[0].minY + 125 * scale),
        CGPoint(x: 162 * scale, y: pages.frames[0].minY + 235 * scale),
        CGPoint(x: 196 * rotatedScale, y: pages.frames[1].minY + 122 * rotatedScale),
    ]
    expect(rects.count == 3 && zip(rects, [0, 0, 1]).allSatisfy { pages.frames[$1].contains($0) },
           "PDF matches are in document order and contained in their pages")
    expect(rects.count == 3 && zip(rects, expected).allSatisfy { $0.contains($1) },
           "PDF highlights cover the text positions, including on a rotated page")

    if rects.count == 3 {
        expect(search.results.current == rects[0], "PDF find starts on the first result")
        search.move(-1)
        expect(search.results.current == rects[2], "PDF previous wraps to the last result")
        search.move(1)
        expect(search.results.current == rects[0], "PDF next wraps to the first result")
    }

    // Hold the PDFKit queue past debounce so old page work finishes after the query has changed.
    let held = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let drained = DispatchSemaphore(value: 0)
    pages.withDocument { _ in
        held.signal()
        _ = release.wait(timeout: .now() + 5)
    }
    expect(held.wait(timeout: .now() + 5) == .success, "PDFKit test gate starts")
    search.start("cafe", in: pages)
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    search.start("missing", in: pages)
    let revealRequest = search.revealRequest
    pages.withDocument { _ in drained.signal() }
    release.signal()
    expect(drained.wait(timeout: .now() + 5) == .success, "superseded PDF page work drains")
    waitForSearch()
    expect(search.results.count == 0 && search.revealRequest == revealRequest,
           "late PDF page results cannot publish after the query changes on the same snapshot")

    search.start("cafe", in: newPages)
    waitForSearch()
    expect(search.results.count == 0, "the replacement snapshot has no results despite its identical page count")
    search.start("", in: pages)
    expect(!search.searching && search.results.current == nil, "an empty PDF query has no results")
    if let imagePages = PDFPages(document: pages.document) {
        search.start("cafe", in: imagePages)
        expect(!search.searching && search.results.current == nil, "image-backed pages have no search results")
    }
}
