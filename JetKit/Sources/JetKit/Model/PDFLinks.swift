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
    private var pending: Set<Int> = []
    var didLoadPage: (() -> Void)?
    private var linksByPage: [Int: [PDFLink]] = [:]

    init(pages: PDFPages) {
        self.pages = pages
    }

    func link(at point: CGPoint) -> PDFLink? {
        let index = firstPage(endingAfter: point.y)
        guard pages.frames.indices.contains(index), pages.frames[index].contains(point) else { return nil }
        load(index)
        return linksByPage[index]?.first { $0.rect.contains(point) }
    }

    func isLoading(at point: CGPoint) -> Bool {
        let index = firstPage(endingAfter: point.y)
        return pending.contains(index) && pages.frames[index].contains(point)
    }

    func prefetch(from minY: CGFloat, through maxY: CGFloat) {
        var index = firstPage(endingAfter: minY)
        while index < pages.count, pages.frames[index].minY <= maxY {
            load(index)
            index += 1
        }
    }

    private func firstPage(endingAfter y: CGFloat) -> Int {
        var lower = 0
        var upper = pages.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if pages.frames[middle].maxY <= y {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func load(_ index: Int) {
        guard linksByPage[index] == nil, pending.insert(index).inserted else { return }
        pages.withDocument { [weak self, pages] document in
            let links = Self.links(on: index, in: document, pages: pages)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending.remove(index)
                self.linksByPage[index] = links
                self.didLoadPage?()
            }
        }
    }

    private nonisolated static func links(on index: Int, in document: PDFDocument?, pages: PDFPages) -> [PDFLink] {
        guard let document, let page = document.page(at: index),
              let transform = pages.pageTransform(index) else { return [] }
        return page.annotations.compactMap { annotation in
            guard annotation.type == "Link",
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
