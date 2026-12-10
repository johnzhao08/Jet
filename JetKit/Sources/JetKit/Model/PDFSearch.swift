#if os(macOS)
import Accessibility
import PDFKit

struct PDFSearchResults {
    struct PageMatches {
        let firstIndex: Int
        let rects: [[CGRect]]
    }

    private(set) var byPage: [Int: PageMatches] = [:]
    private var locations: [CGRect] = []
    private(set) var index = 0

    var count: Int { locations.count }
    var current: CGRect? { locations.isEmpty ? nil : locations[index] }

    mutating func append(_ rects: [[CGRect]], on page: Int) {
        guard !rects.isEmpty else { return }
        byPage[page] = PageMatches(firstIndex: count, rects: rects)
        locations.append(contentsOf: rects.compactMap(\.first))
    }

    mutating func move(_ step: Int) {
        guard count > 0 else { return }
        index = (index + step + count) % count
    }
}

@MainActor
@Observable
final class PDFSearch {
    nonisolated static let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    private(set) var results = PDFSearchResults()
    private(set) var searching = false
    private(set) var revealRequest = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    var canNavigate: Bool { results.count > 0 }

    func start(_ query: String, in pages: PDFPages) {
        clear()
        guard !query.isEmpty, pages.url != nil else { return }
        searching = true
        let generation = self.generation
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            for index in pages.frames.indices {
                guard !Task.isCancelled else { return }
                // Submit one page at a time so link prefetch can run between pages.
                let rects = await withCheckedContinuation { continuation in
                    pages.withDocument { document in
                        let rects = document?.page(at: index).map {
                            Self.matches(query, on: $0, index: index, in: pages)
                        } ?? []
                        continuation.resume(returning: rects)
                    }
                }
                guard let self, self.generation == generation else { return }
                let shouldReveal = self.results.count == 0 && !rects.isEmpty
                self.results.append(rects, on: index)
                if shouldReveal { self.revealRequest += 1 }
            }
            guard let self, self.generation == generation else { return }
            self.searching = false
            let count = self.results.count
            let announcement = switch count {
            case 0: "No results"
            case 1: "1 match"
            default: "\(count) matches"
            }
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    func clear() {
        generation += 1
        task?.cancel()
        task = nil
        results = PDFSearchResults()
        searching = false
    }

    func move(_ step: Int) {
        guard canNavigate else { return }
        results.move(step)
        revealRequest += 1
        AccessibilityNotification.Announcement("\(results.index + 1) of \(results.count)").post()
    }

    nonisolated private static func matches(_ query: String, on page: PDFPage, index: Int,
                                             in pages: PDFPages) -> [[CGRect]] {
        guard let text = page.string as NSString?, let transform = pages.pageTransform(index) else { return [] }
        var remaining = NSRange(location: 0, length: text.length)
        var matches: [[CGRect]] = []
        while remaining.length > 0 {
            let range = text.range(of: query, options: options, range: remaining)
            guard range.location != NSNotFound, range.length > 0 else { break }
            if let selection = page.selection(for: range) {
                let rects = selection.selectionsByLine().compactMap { line -> CGRect? in
                    let rect = line.bounds(for: page).applying(transform).intersection(pages.frames[index])
                    return rect.isEmpty ? nil : rect
                }
                if !rects.isEmpty { matches.append(rects) }
            }
            let end = NSMaxRange(range)
            remaining = NSRange(location: end, length: text.length - end)
        }
        return matches
    }
}
#endif
