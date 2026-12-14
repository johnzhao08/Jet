import Foundation
import CoreGraphics
import PencilKit

/// Where the Pencil really went during one eraser stroke, in page points.
///
/// The object eraser sometimes removes a thin straight stripe of strokes the Pencil never came near (seen on
/// iPad with the page still and a hand resting on the glass), as if PencilKit joined the real path to a stray
/// point. The trace is the path from the Pencil's own touches, so the erasing can be checked against it.
struct EraserTrace {
    private struct Run {
        var page: [CGPoint]
        var screenFirst: CGPoint
        var screenLast: CGPoint
    }

    private var runs: [Run] = []
    /// Jumps that started a new run, in screen points: from, to, and the time between them (seconds).
    private(set) var jumps: [(from: CGPoint, to: CGPoint, seconds: TimeInterval)] = []
    private var lastTime: TimeInterval?

    /// A jump this far on the screen, this fast, is not the hand (a quick flick is a few thousand points a second).
    static let jumpDistance: CGFloat = 60
    static let jumpSpeed: CGFloat = 8000

    var runCount: Int { runs.count }
    var isEmpty: Bool { runs.isEmpty }

    /// Adds a sample: where it is on the page, and on the screen (jumps are judged there, whatever the zoom).
    mutating func add(page: CGPoint, screen: CGPoint, at time: TimeInterval) {
        guard page.x.isFinite, page.y.isFinite, screen.x.isFinite, screen.y.isFinite else { return }
        defer { lastTime = time }
        if let last = runs.last, let lastTime {
            let distance = hypot(screen.x - last.screenLast.x, screen.y - last.screenLast.y)
            let seconds = max(time - lastTime, 0.0001)
            if distance > Self.jumpDistance, distance / CGFloat(seconds) > Self.jumpSpeed {
                jumps.append((last.screenLast, screen, time - lastTime))
                runs.append(Run(page: [page], screenFirst: screen, screenLast: screen))
                return
            }
            runs[runs.count - 1].page.append(page)
            runs[runs.count - 1].screenLast = screen
        } else {
            runs.append(Run(page: [page], screenFirst: screen, screenLast: screen))
        }
    }

    /// Whether every jump is a lone stray sample: one sample off somewhere, with the hand's path picking up again
    /// where it left off. Anything else (a jump that never comes back, a stray first or last sample, a run of
    /// several stray samples) can't be told apart from the hand, so the path isn't trusted to judge erasing.
    var isClear: Bool { strayRuns != nil }

    /// The indices of runs that are lone stray samples, or nil when the jumps aren't all explained that way.
    private var strayRuns: Set<Int>? {
        var stray = Set<Int>()
        for index in runs.indices.dropFirst() {
            if stray.contains(index - 1) { continue }  // the jump back from a stray sample
            let isInterior = index + 1 < runs.count
            guard isInterior, runs[index].page.count == 1 else { return nil }
            let before = runs[index - 1].screenLast, after = runs[index + 1].screenFirst
            guard hypot(after.x - before.x, after.y - before.y) <= Self.jumpDistance else { return nil }
            stray.insert(index)
        }
        return stray
    }

    /// The hand's path in page points: lone stray samples are left out, and the runs on either side of one
    /// are joined again, since the hand went straight from one to the other.
    var path: [[CGPoint]] {
        let stray = strayRuns ?? []
        var path: [[CGPoint]] = []
        var joinNext = false
        for index in runs.indices {
            if stray.contains(index) { joinNext = true; continue }
            if joinNext, !path.isEmpty { path[path.count - 1] += runs[index].page } else { path.append(runs[index].page) }
            joinNext = false
        }
        return path
    }

    var bounds: CGRect {
        path.joined().reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        guard length > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / length, 0), 1)
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}

/// A traced path's segments sorted into a grid, so a point is only measured against the segments near it.
struct EraserPathIndex {
    let bounds: CGRect
    private static let cell: CGFloat = 32
    private var segments: [(CGPoint, CGPoint)] = []
    private var grid: [Int64: [Int]] = [:]

    init(_ path: [[CGPoint]]) {
        bounds = path.joined().reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        for run in path {
            guard let first = run.first else { continue }
            let pairs = run.count == 1 ? [(first, first)] : Array(zip(run, run.dropFirst()))
            for (a, b) in pairs {
                let index = segments.count
                segments.append((a, b))
                let box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                for key in Self.cells(covering: box) { grid[key, default: []].append(index) }
            }
        }
    }

    /// Whether `point` is within `reach` of the path.
    func reaches(_ point: CGPoint, within reach: CGFloat) -> Bool {
        let box = CGRect(x: point.x - reach, y: point.y - reach, width: 2 * reach, height: 2 * reach)
        guard !bounds.isNull, box.intersects(bounds.insetBy(dx: -1, dy: -1)) else { return false }
        for key in Self.cells(covering: box) {
            for index in grid[key] ?? [] where EraserTrace.distance(from: point, toSegment: segments[index].0,
                                                                     segments[index].1) <= reach {
                return true
            }
        }
        return false
    }

    private static func cells(covering box: CGRect) -> [Int64] {
        let x0 = Int64((box.minX / cell).rounded(.down)), x1 = Int64((box.maxX / cell).rounded(.down))
        let y0 = Int64((box.minY / cell).rounded(.down)), y1 = Int64((box.maxY / cell).rounded(.down))
        guard x1 >= x0, y1 >= y0 else { return [] }
        var keys: [Int64] = []
        keys.reserveCapacity(Int((x1 - x0 + 1) * (y1 - y0 + 1)))
        for x in x0...x1 { for y in y0...y1 { keys.append((x << 32) ^ (y & 0xFFFF_FFFF)) } }
        return keys
    }
}

enum EraserGuard {
    /// How far from the traced path a removed stroke may be and still count as touched: the eraser's own
    /// reach plus room for PencilKit's hit-testing and the gap between samples.
    static let reach: CGFloat = 24

    /// What one object-eraser stroke did, judged against where the Pencil went.
    struct Verdict {
        /// The drawing with every stroke the Pencil never came near put back, in its old place.
        let repaired: PKDrawing
        /// The strokes put back.
        let stray: [PKStroke]
        /// All strokes the change removed.
        let removed: [PKStroke]
    }

    /// Checks one eraser stroke's change, from the drawing when the Pencil touched down (`old`) to now (`new`).
    /// Returns nil when nothing needs putting back, and whenever the answer isn't certain: the change added or
    /// altered strokes, strokes can't be told apart, the path isn't clear, or every removed stroke was within
    /// reach of the path.
    static func check(old: PKDrawing, new: PKDrawing, trace: EraserTrace) -> Verdict? {
        let oldStrokes = old.strokes, newStrokes = new.strokes
        guard newStrokes.count < oldStrokes.count, trace.isClear, !trace.isEmpty else { return nil }
        let oldKeys = oldStrokes.map(StrokeKey.init)
        // Two strokes that look the same could be matched the wrong way round: leave such a page alone.
        guard Set(oldKeys).count == oldKeys.count else { return nil }
        let newKeys = newStrokes.map(StrokeKey.init)
        // The new strokes must be the old ones with some left out, in order.
        var survivor = [Int?](repeating: nil, count: oldStrokes.count)
        var next = 0
        for index in oldKeys.indices where next < newKeys.count && oldKeys[index] == newKeys[next] {
            survivor[index] = next
            next += 1
        }
        guard next == newKeys.count else { return nil }
        let pathIndex = EraserPathIndex(trace.path)
        var removed: [PKStroke] = []
        var stray: [PKStroke] = []
        var strokes: [PKStroke] = []
        for index in oldStrokes.indices {
            if let kept = survivor[index] {
                strokes.append(newStrokes[kept])
                continue
            }
            let stroke = oldStrokes[index]
            removed.append(stroke)
            if !touched(stroke, by: pathIndex) {
                stray.append(stroke)
                strokes.append(stroke)
            }
        }
        guard !stray.isEmpty else { return nil }
        return Verdict(repaired: PKDrawing(strokes: strokes), stray: stray, removed: removed)
    }

    /// Whether some part of `stroke` (as drawn, with its transform and width) is within reach of `path`.
    static func touched(_ stroke: PKStroke, by index: EraserPathIndex) -> Bool {
        let t = stroke.transform
        // The transform's largest stretch, rounded up: never smaller than how much it widens the stroke.
        let scale = max(sqrt(t.a * t.a + t.b * t.b + t.c * t.c + t.d * t.d), 0.0001)
        let halfWidth = (stroke.path.map { max($0.size.width, $0.size.height) }.max() ?? 0) / 2 * scale
        let reach = Self.reach + halfWidth
        guard !index.bounds.isNull,
              !index.bounds.insetBy(dx: -reach, dy: -reach).intersection(stroke.renderBounds).isNull else { return false }
        // Points every 3 page points along the stroke's centre.
        var points = stroke.path.interpolatedPoints(by: .distance(3 / scale)).map { $0.location.applying(t) }
        if points.isEmpty { points = [CGPoint(x: stroke.renderBounds.midX, y: stroke.renderBounds.midY)] }
        return points.contains { index.reaches($0, within: reach) }
    }

    /// What tells strokes apart: PencilKit's strokes aren't Equatable.
    struct StrokeKey: Hashable {
        let values: [Double]
        let inkType: String
        let hasMask: Bool

        init(_ stroke: PKStroke) {
            let t = stroke.transform, b = stroke.renderBounds, path = stroke.path
            let first = path.first?.location ?? .zero, last = path.last?.location ?? .zero
            values = [path.creationDate.timeIntervalSinceReferenceDate, Double(path.count),
                      t.a, t.b, t.c, t.d, t.tx, t.ty, b.minX, b.minY, b.width, b.height,
                      first.x, first.y, last.x, last.y].map { Double($0) }
            inkType = stroke.ink.inkType.rawValue
            hasMask = stroke.mask != nil
        }
    }

    // MARK: Log

    /// Notes of stray erasing, kept on this device (outside the vault, so never synced), to find out what makes
    /// PencilKit do it. Newest last; trimmed to the last ~150 KB.
    static var logURL: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return folder.appendingPathComponent("eraser-log.txt")
    }

    private static let logQueue = DispatchQueue(label: "Jet.EraserGuard.log", qos: .utility)

    /// Appends a line to the log off the main thread.
    static func log(_ line: String) {
        let stamped = ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
        let url = logURL
        logQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(stamped.utf8))
            let size = (try? handle.offset()) ?? 0
            try? handle.close()
            if size > 200_000, let text = try? String(contentsOf: url, encoding: .utf8) {
                try? String(text.suffix(150_000)).write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    static func describe(_ rect: CGRect) -> String {
        rect.isNull ? "none" : String(format: "(%.0f,%.0f %.0fx%.0f)", rect.minX, rect.minY, rect.width, rect.height)
    }

    static func describe(_ point: CGPoint) -> String { String(format: "(%.0f,%.0f)", point.x, point.y) }
}
