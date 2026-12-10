import PDFKit

struct PDFLink: Sendable {
    enum Target: Sendable {
        case page(Int, x: CGFloat?, y: CGFloat?)
        case web(URL)
    }

    let rect: CGRect
    let target: Target
}

/// Main-thread link cache. PDFKit reads run on the PDFPages snapshot queue.
@MainActor
final class PDFLinks {
    let pages: PDFPages
    private var visiblePages = 0..<0
    private var nearbyPages = 0..<0
    private var requestedPage: Int?
    private var isWorking = false
    var didLoadPage: (() -> Void)?
    private var linksByPage: [Int: [PDFLink]] = [:]

    init(pages: PDFPages) {
        self.pages = pages
    }

    func link(at point: CGPoint) -> PDFLink? {
        let index = pages.firstPage(endingAfter: point.y)
        guard pages.frames.indices.contains(index), pages.frames[index].contains(point) else { return nil }
        if !isPageLoaded(index) {
            requestedPage = index
            loadNextPage()
        }
        return linksByPage[index]?.first { $0.rect.contains(point) }
    }

    func isPageLoaded(_ index: Int) -> Bool {
        linksByPage[index] != nil
    }

    func isLoading(at point: CGPoint) -> Bool {
        let index = pages.firstPage(endingAfter: point.y)
        return pages.frames.indices.contains(index) && pages.frames[index].contains(point)
            && !isPageLoaded(index)
    }

    func prefetch(from minY: CGFloat, through maxY: CGFloat) {
        let visible = pageRange(from: minY, through: maxY)
        let nearby = pageRange(from: minY - PDFPages.gap, through: maxY + PDFPages.gap)
        if visible != visiblePages || nearby != nearbyPages {
            requestedPage = nil
            visiblePages = visible
            nearbyPages = nearby
        }
        loadNextPage()
    }

    private func pageRange(from minY: CGFloat, through maxY: CGFloat) -> Range<Int> {
        let start = pages.firstPage(endingAfter: minY)
        let end = pages.firstPage(endingAfter: maxY)
        let includesEnd = end < pages.count && pages.frames[end].minY <= maxY
        return start..<(includesEnd ? end + 1 : end)
    }

    private func loadNextPage() {
        guard !isWorking else { return }
        let requested = requestedPage.flatMap { isPageLoaded($0) ? nil : $0 }
        guard let index = visiblePages.first(where: { !isPageLoaded($0) })
            ?? requested ?? nearbyPages.first(where: { !isPageLoaded($0) }) else { return }
        isWorking = true
        // Pick again on the main thread after each page so scroll updates can replace the wanted range.
        pages.withDocument { [weak self, weak pages] document in
            guard let pages else { return }
            let links = Self.links(on: index, in: document, pages: pages)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.linksByPage[index] = links
                self.isWorking = false
                self.didLoadPage?()
                self.loadNextPage()
            }
        }
    }

    private nonisolated static func links(on index: Int, in document: PDFDocument?, pages: PDFPages) -> [PDFLink] {
        guard let document, let page = document.page(at: index),
              let transform = pages.pageTransform(index) else { return [] }
        return page.annotations.compactMap { annotation in
            guard annotation.type == "Link", annotation.shouldDisplay,
                  let target = target(for: annotation, in: document, pages: pages) else { return nil }
            return PDFLink(rect: annotation.bounds.applying(transform), target: target)
        }
    }

    private nonisolated static func target(for annotation: PDFAnnotation, in document: PDFDocument, pages: PDFPages) -> PDFLink.Target? {
        let action = annotation.action
        if let destination = annotation.destination ?? (action as? PDFActionGoTo)?.destination {
            guard let page = destination.page else { return nil }
            let index = document.index(for: page)
            guard let transform = pages.pageTransform(index) else { return nil }
            let point = destination.point
            let x = point.x == kPDFDestinationUnspecifiedValue ? nil : point.x
            let y = point.y == kPDFDestinationUnspecifiedValue ? nil : point.y
            guard x?.isFinite != false, y?.isFinite != false else { return nil }
            if abs(transform.b) > abs(transform.d) {
                return .page(index, x: y.map { $0 * transform.c + transform.tx },
                             y: x.map { $0 * transform.b + transform.ty })
            }
            return .page(index, x: x.map { $0 * transform.a + transform.tx },
                         y: y.map { $0 * transform.d + transform.ty })
        }
        if let url = (action as? PDFActionURL)?.url,
           let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
            return .web(url)
        }
        return nil
    }
}
