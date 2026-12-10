#if os(macOS)
import Combine
import PDFKit

struct PDFSearchResults {
    let matches: [[CGRect]]
    private(set) var index = 0

    init(matches: [[CGRect]] = []) { self.matches = matches }

    var current: CGRect? { matches.isEmpty ? nil : matches[index].first }

    mutating func move(_ step: Int) {
        guard !matches.isEmpty else { return }
        index = (index + step + matches.count) % matches.count
    }
}

/// PDFKit searches asynchronously. Publish the result together so the count and cursor stay in sync.
@MainActor
@Observable
final class PDFSearch {
    static let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    private(set) var pages: PDFPages?
    private(set) var results = PDFSearchResults()
    private(set) var searching = false
    private(set) var revealRequest = 0
    @ObservationIgnored private var document: PDFDocument?
    @ObservationIgnored private var observers: [AnyCancellable] = []
    @ObservationIgnored private var pending: [[CGRect]] = []

    func start(_ query: String, in pages: PDFPages) {
        clear()
        self.pages = pages
        guard !query.isEmpty, let url = pages.url, let document = PDFDocument(url: url),
              document.pageCount == pages.count else { return }
        self.document = document
        searching = true
        let notifications = NotificationCenter.default
        observers = [
            notifications.publisher(for: .PDFDocumentDidFindMatch, object: document)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] notification in
                    guard let self, self.document === notification.object as? PDFDocument,
                          let selection = notification.userInfo?[PDFDocumentFoundSelectionKey] as? PDFSelection else { return }
                    let rects = Self.rects(for: selection, in: pages, document: document)
                    if !rects.isEmpty { self.pending.append(rects) }
                },
            notifications.publisher(for: .PDFDocumentDidEndFind, object: document)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] notification in
                    guard let self, self.document === notification.object as? PDFDocument else { return }
                    self.results = PDFSearchResults(matches: self.pending)
                    self.revealRequest += 1
                    self.pending = []
                    self.searching = false
                },
        ]
        document.beginFindString(query, withOptions: Self.options)
    }

    func clear() {
        observers.removeAll()
        document?.cancelFindString()
        document = nil
        pages = nil
        pending = []
        results = PDFSearchResults()
        searching = false
    }

    func move(_ step: Int) {
        results.move(step)
        revealRequest += 1
    }

    static func rects(for selection: PDFSelection, in pages: PDFPages, document: PDFDocument) -> [CGRect] {
        selection.selectionsByLine().flatMap { line in
            line.pages.compactMap { page in
                let index = document.index(for: page)
                guard let transform = pages.pageTransform(index) else { return nil }
                let rect = line.bounds(for: page).applying(transform).intersection(pages.frames[index])
                return rect.isEmpty ? nil : rect
            }
        }
    }
}
#endif
