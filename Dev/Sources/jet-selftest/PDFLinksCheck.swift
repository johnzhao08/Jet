import PDFKit
@testable import JetKit

@MainActor
func checkPDFLinks(work: URL) throws {
    print("13a. PDF links")
    let data = NSMutableData()
    var media = CGRect(x: 0, y: 0, width: 400, height: 500)
    guard let consumer = CGDataConsumer(data: data),
          let context = CGContext(consumer: consumer, mediaBox: &media, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    for _ in 0..<3 {
        context.beginPDFPage(nil)
        context.endPDFPage()
    }
    context.closePDF()

    guard let document = PDFDocument(data: data as Data),
          let first = document.page(at: 0), let second = document.page(at: 1) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let crop = CGRect(x: 30, y: 40, width: 300, height: 400)
    first.setBounds(crop, for: .cropBox)
    second.setBounds(crop, for: .cropBox)
    second.rotation = 90

    func addLink(on page: PDFPage, at x: CGFloat, action: PDFAction, visible: Bool = true) {
        let link = PDFAnnotation(bounds: CGRect(x: x, y: 100, width: 20, height: 20),
                                 forType: .link, withProperties: nil)
        link.action = action
        link.shouldDisplay = visible
        page.addAnnotation(link)
    }

    let web = URL(string: "https://example.com")!
    addLink(on: first, at: 50, action: PDFActionGoTo(destination: PDFDestination(page: second, at: CGPoint(x: 90, y: 120))))
    addLink(on: first, at: 100, action: PDFActionURL(url: web))
    addLink(on: first, at: 125, action: PDFActionURL(url: web), visible: false)
    addLink(on: first, at: 150, action: PDFActionURL(url: URL(fileURLWithPath: "/tmp/ignored")))
    let omittedX = CGPoint(x: kPDFDestinationUnspecifiedValue, y: crop.midY)
    addLink(on: first, at: 200, action: PDFActionGoTo(destination: PDFDestination(page: first, at: omittedX)))
    addLink(on: first, at: 250, action: PDFActionGoTo(destination: PDFDestination(page: second, at: omittedX)))
    addLink(on: first, at: 280, action: PDFActionGoTo(destination: PDFDestination(
        page: second, at: CGPoint(x: crop.midX, y: kPDFDestinationUnspecifiedValue))))
    addLink(on: second, at: 50, action: PDFActionURL(url: web))
    let url = work.appendingPathComponent("Links.pdf")
    guard document.write(to: url), let pages = PDFPages(url: url),
          let normal = pages.pageTransform(0), let rotated = pages.pageTransform(1) else {
        throw CocoaError(.fileReadCorruptFile)
    }

    for cancellationCheck in [1, 2, 4] {
        var checks = 0
        let cancelled = PDFPages(url: url) {
            checks += 1
            return checks >= cancellationCheck
        }
        expect(cancelled == nil && checks == cancellationCheck,
               "PDF loading stops at cancellation check \(cancellationCheck)")
    }

    func corners(_ rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
    }
    func near(_ a: CGPoint, _ b: CGPoint) -> Bool {
        hypot(a.x - b.x, a.y - b.y) < 0.01
    }
    let pdfCorners = corners(crop)
    let frame = corners(pages.frames[0])
    let rotatedFrame = corners(pages.frames[1])
    expect(zip(pdfCorners.map { $0.applying(normal) }, [frame[3], frame[2], frame[1], frame[0]]).allSatisfy { near($0, $1) },
           "the unrotated PDF crop corners map to the page frame")
    expect(zip(pdfCorners.map { $0.applying(rotated) }, [rotatedFrame[0], rotatedFrame[3], rotatedFrame[2], rotatedFrame[1]]).allSatisfy { near($0, $1) },
           "the 90-degree PDF crop corners map to the page frame")

    let inPlaceURL = work.appendingPathComponent("InPlaceLinks.pdf")
    try FileManager.default.copyItem(at: url, to: inPlaceURL)
    guard let inPlacePages = PDFPages(url: inPlaceURL) else { throw CocoaError(.fileReadCorruptFile) }

    let replacementWeb = URL(string: "https://example.org")!
    first.annotations.first { ($0.action as? PDFActionURL)?.url == web }?.action = PDFActionURL(url: replacementWeb)
    guard let replacement = document.dataRepresentation() else { throw CocoaError(.fileWriteUnknown) }
    try replacement.write(to: url, options: .atomic)
    guard let freshPages = PDFPages(url: url) else { throw CocoaError(.fileReadCorruptFile) }

    document.removePage(at: 2)
    guard let shorter = document.dataRepresentation() else { throw CocoaError(.fileWriteUnknown) }
    do {
        let handle = try FileHandle(forWritingTo: inPlaceURL)
        defer { try? handle.close() }
        try handle.write(contentsOf: shorter)
        try handle.truncate(atOffset: UInt64(shorter.count))
    }
    expect(PDFPages(url: inPlaceURL)?.count == 2, "the in-place PDF rewrite has two pages")
    expect(inPlacePages.count == 3 && inPlacePages.document.numberOfPages == 3,
           "the open PDF snapshot keeps three pages after the in-place rewrite")

    func loadLinks(_ pages: PDFPages) -> PDFLinks {
        let links = PDFLinks(pages: pages)
        var loaded = 0
        links.didLoadPage = { loaded += 1 }
        let hit = CGPoint(x: pages.frames[0].midX, y: pages.frames[0].midY)
        expect(links.link(at: hit) == nil && links.isLoading(at: hit),
               "the first PDF lookup returns while its page loads")
        links.prefetch(from: 0, through: pages.height)
        let deadline = Date().addingTimeInterval(5)
        while loaded < pages.count, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        expect(loaded == pages.count && !links.isLoading(at: hit), "PDF pages publish links to the main thread")
        links.didLoadPage = nil
        return links
    }

    let scrollingLinks = PDFLinks(pages: pages)
    var loadedPages: [Int] = []
    scrollingLinks.didLoadPage = {
        loadedPages = pages.frames.indices.filter { scrollingLinks.isPageLoaded($0) }
    }
    scrollingLinks.prefetch(from: 0, through: pages.frames[1].midY)
    scrollingLinks.prefetch(from: pages.frames[2].midY, through: pages.frames[2].midY)
    let deadline = Date().addingTimeInterval(5)
    while !loadedPages.contains(2), Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(loadedPages == [0, 2], "PDF link prefetch skips queued pages that scrolled out of range")
    scrollingLinks.didLoadPage = nil

    let links = loadLinks(pages)
    let normalScale = pages.frames[0].width / crop.width
    let rotatedScale = pages.frames[1].width / crop.height
    func firstPagePoint(_ x: CGFloat) -> CGPoint {
        CGPoint(x: (x - crop.minX) * normalScale, y: pages.frames[0].minY + (crop.maxY - 110) * normalScale)
    }
    let expectedDestination = CGPoint(x: 80 * rotatedScale, y: pages.frames[1].minY + 60 * rotatedScale)
    if case .page(let index, let x, let y)? = links.link(at: firstPagePoint(60))?.target {
        expect(index == 1 && x.map { abs($0 - expectedDestination.x) < 0.01 } == true
               && y.map { abs($0 - expectedDestination.y) < 0.01 } == true,
               "the PDF GoTo link points to the expected location on the rotated page")
    } else {
        expect(false, "the PDF GoTo link points to the expected location on the rotated page")
    }
    if case .page(0, nil, let y)? = links.link(at: firstPagePoint(210))?.target {
        expect(y == pages.frames[0].midY, "an omitted PDF x keeps the specified halfway-down y")
    } else {
        expect(false, "an omitted PDF x keeps the specified halfway-down y")
    }
    if case .page(let index, let x, nil)? = links.link(at: firstPagePoint(260))?.target {
        expect(x.map { abs($0 - pages.frames[1].midX) < 0.01 } == true,
               "rotating an omitted PDF x leaves the vertical scroll position unspecified")
        let zoom: CGFloat = 2
        let viewportHeight = 400 / zoom
        let viewportTop = pages.frames[0].minY + 50
        let target = pages.linkDestinationY(page: index, y: nil, viewportTop: viewportTop, viewportHeight: viewportHeight)
        expect(index == 1 && target == pages.frames[1].minY + 50,
               "a cross-page link with only x preserves the viewport offset on the destination page")
        let clamped = pages.linkDestinationY(page: index, y: nil, viewportTop: pages.frames[0].maxY - 1,
                                             viewportHeight: viewportHeight)
        expect(clamped.map { abs(pages.frames[1].maxY - $0 - viewportHeight) < 0.01 } == true,
               "a partial link to a shorter page fills the viewport at 2x zoom")
        let tallViewport = pages.frames[1].height + 50
        let top = pages.linkDestinationY(page: index, y: nil, viewportTop: viewportTop, viewportHeight: tallViewport)
        expect(top == pages.frames[1].minY, "a short destination page is fully visible in a taller viewport")
    } else {
        expect(false, "rotating an omitted PDF x leaves the vertical scroll position unspecified")
    }
    if case .page(1, nil, let y)? = links.link(at: firstPagePoint(290))?.target {
        expect(y.map { abs($0 - pages.frames[1].midY) < 0.01 } == true,
               "a rotated PDF destination uses the specified x as vertical position")
    } else {
        expect(false, "a rotated PDF destination uses the specified x as vertical position")
    }
    if case .web(let url)? = links.link(at: firstPagePoint(110))?.target {
        expect(url == web, "the original PDF snapshot keeps its link after atomic replacement")
    } else {
        expect(false, "the original PDF snapshot keeps its link after atomic replacement")
    }
    if case .web(let url)? = loadLinks(freshPages).link(at: firstPagePoint(110))?.target {
        expect(url == replacementWeb, "a fresh PDF snapshot follows the replacement file's link")
    } else {
        expect(false, "a fresh PDF snapshot follows the replacement file's link")
    }
    for (snapshot, expectedURL) in [(inPlacePages, web), (PDFPages(url: inPlaceURL), replacementWeb)] {
        if let snapshot, case .web(let url)? = loadLinks(snapshot).link(at: firstPagePoint(110))?.target {
            expect(url == expectedURL, "PDF links use the bytes captured when each in-place snapshot opened")
        } else {
            expect(false, "PDF links use the bytes captured when each in-place snapshot opened")
        }
    }
    let rotatedHit = CGPoint(x: 70 * rotatedScale, y: pages.frames[1].minY + 30 * rotatedScale)
    if case .web(let url)? = links.link(at: rotatedHit)?.target {
        expect(url == web, "the PDF link on the rotated page is hit at the expected point")
    } else {
        expect(false, "the PDF link on the rotated page is hit at the expected point")
    }
    expect(links.link(at: firstPagePoint(135)) == nil, "the hidden PDF link is ignored")
    expect(links.link(at: firstPagePoint(160)) == nil, "the PDF file URL link is ignored")
}
