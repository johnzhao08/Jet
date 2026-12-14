import Foundation
import CoreGraphics
import PencilKit

/// Where the Pencil really went during one eraser stroke, in page points.
///
/// The object eraser sometimes removes a thin straight stripe of strokes the Pencil never came near (seen on
/// iPad with the page still and a hand resting on the glass), as if PencilKit joined the real path to a stray
/// point. The trace is the path from the Pencil's own touches, so the erasing can be checked against it.
struct EraserTrace {
    /// Runs of samples. A jump no hand can make starts a new run, so a stray sample isn't joined to the rest.
    private(set) var runs: [[CGPoint]] = []
    /// Jumps that started a new run: from, to, and the time between them (seconds).
    private(set) var jumps: [(from: CGPoint, to: CGPoint, seconds: TimeInterval)] = []
    private var lastTime: TimeInterval?
    /// When the stroke's last sample came (a touch timestamp).
    var endTime: TimeInterval? { lastTime }

    /// A jump this far, this fast, is not the hand (a quick flick is a few thousand points a second).
    static let jumpDistance: CGFloat = 60
    static let jumpSpeed: CGFloat = 8000

    mutating func add(_ point: CGPoint, at time: TimeInterval) {
        guard point.x.isFinite, point.y.isFinite else { return }
        if let last = runs.last?.last, let lastTime {
            let distance = hypot(point.x - last.x, point.y - last.y)
            let seconds = max(time - lastTime, 0.0001)
            if distance > Self.jumpDistance, distance / CGFloat(seconds) > Self.jumpSpeed {
                jumps.append((last, point, time - lastTime))
                runs.append([point])
                self.lastTime = time
                return
            }
            runs[runs.count - 1].append(point)
        } else {
            runs.append([point])
        }
        lastTime = time
    }

    /// The runs that are the hand's path: a lone sample between two jumps is a stray and is left out.
    var path: [[CGPoint]] {
        runs.count > 1 ? runs.filter { $0.count > 1 } : runs
    }

    var bounds: CGRect {
        path.joined().reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// The shortest distance from `point` to the traced path.
    func distance(to point: CGPoint) -> CGFloat {
        var best = CGFloat.infinity
        for run in path {
            guard let first = run.first else { continue }
            if run.count == 1 { best = min(best, hypot(point.x - first.x, point.y - first.y)); continue }
            for (a, b) in zip(run, run.dropFirst()) { best = min(best, Self.distance(from: point, toSegment: a, b)) }
        }
        return best
    }

    private static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        guard length > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / length, 0), 1)
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}

enum EraserGuard {
    /// How far from the traced path a removed stroke may be and still count as touched: the eraser's own
    /// reach plus room for PencilKit's hit-testing and the gap between samples.
    static let reach: CGFloat = 24

    /// What an object-eraser change did, judged against where the Pencil went.
    struct Verdict {
        /// The drawing with every stroke the Pencil never came near put back, in its old place.
        let repaired: PKDrawing
        /// The strokes put back.
        let stray: [PKStroke]
        /// All strokes the change removed.
        let removed: [PKStroke]
    }

    /// Checks a change from `old` to `new` that only removed strokes (an object eraser). Returns nil when nothing
    /// needs putting back: the change added or altered strokes, there is no trace, or every removed stroke was
    /// within reach of the Pencil's path in one of `traces`.
    static func check(old: PKDrawing, new: PKDrawing, traces: [EraserTrace]) -> Verdict? {
        let traces = traces.filter { !$0.path.isEmpty }
        guard !traces.isEmpty, new.strokes.count < old.strokes.count else { return nil }
        // The new strokes must be the old ones with some left out, in order.
        var kept = [Bool](repeating: false, count: old.strokes.count)
        var next = 0
        for (index, stroke) in old.strokes.enumerated() where next < new.strokes.count && same(stroke, new.strokes[next]) {
            kept[index] = true
            next += 1
        }
        guard next == new.strokes.count else { return nil }
        var removed: [PKStroke] = []
        var restore = kept
        for (index, stroke) in old.strokes.enumerated() where !kept[index] {
            removed.append(stroke)
            if !touched(stroke, by: traces) { restore[index] = true }
        }
        let stray = old.strokes.indices.filter { restore[$0] && !kept[$0] }.map { old.strokes[$0] }
        guard !stray.isEmpty else { return nil }
        let strokes = old.strokes.indices.filter { restore[$0] }.map { old.strokes[$0] }
        return Verdict(repaired: PKDrawing(strokes: strokes), stray: stray, removed: removed)
    }

    /// Whether some part of `stroke` is within reach of a traced path.
    static func touched(_ stroke: PKStroke, by traces: [EraserTrace]) -> Bool {
        let halfWidth = stroke.path.map { max($0.size.width, $0.size.height) / 2 }.max() ?? 0
        let reach = Self.reach + halfWidth
        let near = traces.filter { !$0.bounds.insetBy(dx: -reach, dy: -reach).intersection(stroke.renderBounds).isNull }
        guard !near.isEmpty else { return false }
        var points = stroke.path.interpolatedPoints(by: .distance(3)).map { $0.location.applying(stroke.transform) }
        if points.isEmpty { points = [CGPoint(x: stroke.renderBounds.midX, y: stroke.renderBounds.midY)] }
        return points.contains { point in near.contains { $0.distance(to: point) <= reach } }
    }

    /// The same stroke: PencilKit's strokes aren't Equatable, so compare what identifies one.
    static func same(_ a: PKStroke, _ b: PKStroke) -> Bool {
        a.path.creationDate == b.path.creationDate && a.path.count == b.path.count
            && a.transform == b.transform && a.renderBounds == b.renderBounds && a.ink.inkType == b.ink.inkType
    }

    // MARK: Log

    /// Notes of stray erasing, kept on this device (outside the vault, so never synced), to find out what makes
    /// PencilKit do it. Newest last; trimmed to the last ~200 KB.
    static var logURL: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return folder.appendingPathComponent("eraser-log.txt")
    }

    static func log(_ line: String) {
        let url = logURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        text += ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
        if text.utf8.count > 200_000 { text = String(text.suffix(150_000)) }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func describe(_ rect: CGRect) -> String {
        rect.isNull ? "none" : String(format: "(%.0f,%.0f %.0fx%.0f)", rect.minX, rect.minY, rect.width, rect.height)
    }

    static func describe(_ point: CGPoint) -> String { String(format: "(%.0f,%.0f)", point.x, point.y) }
}
