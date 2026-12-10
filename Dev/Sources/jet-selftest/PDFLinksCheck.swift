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
    for _ in 0..<2 {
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

    func addLink(on page: PDFPage, at x: CGFloat, action: PDFAction) {
        let link = PDFAnnotation(bounds: CGRect(x: x, y: 100, width: 20, height: 20),
                                 forType: .link, withProperties: nil)
        link.action = action
        page.addAnnotation(link)
    }

    let web = URL(string: "https://example.com")!
    addLink(on: first, at: 50, action: PDFActionGoTo(destination: PDFDestination(page: second, at: CGPoint(x: 90, y: 120))))
    addLink(on: first, at: 100, action: PDFActionURL(url: web))
    addLink(on: first, at: 150, action: PDFActionURL(url: URL(fileURLWithPath: "/tmp/ignored")))
    addLink(on: second, at: 50, action: PDFActionURL(url: web))
    let url = work.appendingPathComponent("Links.pdf")
    guard document.write(to: url), let pages = PDFPages(url: url),
          let normal = pages.pageTransform(0), let rotated = pages.pageTransform(1) else {
        throw CocoaError(.fileReadCorruptFile)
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

    let links = PDFLinks(pages: pages)
    let normalScale = pages.frames[0].width / crop.width
    let rotatedScale = pages.frames[1].width / crop.height
    func firstPagePoint(_ x: CGFloat) -> CGPoint {
        CGPoint(x: (x - crop.minX) * normalScale, y: pages.frames[0].minY + (crop.maxY - 110) * normalScale)
    }
    let expectedDestination = CGPoint(x: 80 * rotatedScale, y: pages.frames[1].minY + 60 * rotatedScale)
    if case .page(let index, let point)? = links.link(at: firstPagePoint(60))?.target {
        expect(index == 1 && point.map { near($0, expectedDestination) } == true,
               "the PDF GoTo link points to the expected location on the rotated page")
    } else {
        expect(false, "the PDF GoTo link points to the expected location on the rotated page")
    }
    if case .web(let url)? = links.link(at: firstPagePoint(110))?.target {
        expect(url == web, "the PDF web link opens the expected URL")
    } else {
        expect(false, "the PDF web link opens the expected URL")
    }
    let rotatedHit = CGPoint(x: 70 * rotatedScale, y: pages.frames[1].minY + 30 * rotatedScale)
    if case .web(let url)? = links.link(at: rotatedHit)?.target {
        expect(url == web, "the PDF link on the rotated page is hit at the expected point")
    } else {
        expect(false, "the PDF link on the rotated page is hit at the expected point")
    }
    expect(links.link(at: firstPagePoint(160)) == nil, "the PDF file URL link is ignored")
}
