import PDFKit

struct PDFLink {
    enum Target {
        case page(Int, x: CGFloat?, y: CGFloat?)
        case web(URL)
    }

    let rect: CGRect
    let target: Target
}

/// Main-thread link lookup. Read annotations only for pages the pointer visits.
@MainActor
final class PDFLinks {
    let pages: PDFPages
    private lazy var document = pages.data.flatMap { PDFDocument(data: $0) }
    private var linksByPage: [Int: [PDFLink]] = [:]

    init(pages: PDFPages) {
        self.pages = pages
    }

    func link(at point: CGPoint) -> PDFLink? {
        guard let index = pages.frames.firstIndex(where: { $0.contains(point) }) else { return nil }
        if linksByPage[index] == nil {
            linksByPage[index] = links(on: index)
        }
        return linksByPage[index]?.first { $0.rect.contains(point) }
    }

    private func links(on index: Int) -> [PDFLink] {
        guard let document, let page = document.page(at: index),
              let transform = pages.pageTransform(index) else { return [] }
        return page.annotations.compactMap { annotation in
            guard annotation.type == "Link",
                  let target = target(for: annotation, in: document) else { return nil }
            return PDFLink(rect: annotation.bounds.applying(transform), target: target)
        }
    }

    private func target(for annotation: PDFAnnotation, in document: PDFDocument) -> PDFLink.Target? {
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
