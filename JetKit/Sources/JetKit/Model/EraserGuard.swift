import Foundation
import CoreGraphics
import PencilKit

/// Where the Pencil really went during one eraser stroke, in page points.
///
/// The object eraser sometimes removes a thin straight stripe of strokes the Pencil never came near. PencilKit
/// measures each eraser sample in the coordinates of the drawing it hit when the stroke began, and a pen stroke
/// it finishes during the eraser stroke clears that (`-[PKTiledView _copyFromCanvas:intoAttachment:hideCanvas:
/// strokes:]`); the next samples are then in the live canvas's own coordinates, and it erases the straight line
/// from the real point to the wrong one, then along the wrong path. It happens when the eraser touches down
/// before PencilKit has finished the last pen stroke: a quick switch from pen to eraser, or a busy main thread.
/// The trace is the path from the Pencil's own touches, so the erasing can be checked against it.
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
    private var firstTime: TimeInterval?
    /// How many samples were added, and the time from the first to the last (seconds).
    private(set) var sampleCount = 0
    var duration: TimeInterval { (lastTime ?? 0) - (firstTime ?? lastTime ?? 0) }

    /// A jump this far on the screen, this fast, is not the hand (a quick flick is a few thousand points a second).
    static let jumpDistance: CGFloat = 60
    static let jumpSpeed: CGFloat = 8000

    var runCount: Int { runs.count }
    var isEmpty: Bool { runs.isEmpty }

    /// Adds a sample: where it is on the page, and on the screen (jumps are judged there, whatever the zoom).
    mutating func add(page: CGPoint, screen: CGPoint, at time: TimeInterval) {
        guard page.x.isFinite, page.y.isFinite, screen.x.isFinite, screen.y.isFinite else { return }
        defer { lastTime = time }
        sampleCount += 1
        if firstTime == nil { firstTime = time }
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

    /// How a page changed: some old strokes left out, the rest in their order, and maybe strokes added after
    /// them. PencilKit adds a pen stroke only once it has finished it, a moment after the Pencil lifts, so an
    /// eraser stroke started straight after writing can see that stroke arrive after its own snapshot.
    struct Change {
        /// For each old stroke, where it is in the new page, or nil when it was removed.
        let survivor: [Int?]
        /// How many old strokes were removed.
        let removedCount: Int
        /// The new page's strokes that the old page didn't have, all after the surviving ones.
        let added: Range<Int>
    }

    /// Nil when the page changed any other way (strokes altered, reordered or added among the old ones), or
    /// when two old strokes look the same and could be matched the wrong way round.
    static func change(old oldStrokes: [PKStroke], new newStrokes: [PKStroke]) -> Change? {
        let oldKeys = oldStrokes.map(StrokeKey.init)
        let oldSet = Set(oldKeys)
        guard oldSet.count == oldKeys.count else { return nil }
        let newKeys = newStrokes.map(StrokeKey.init)
        var survivor = [Int?](repeating: nil, count: oldStrokes.count)
        var next = 0
        for index in oldKeys.indices where next < newKeys.count && oldKeys[index] == newKeys[next] {
            survivor[index] = next
            next += 1
        }
        // Whatever follows the survivors must be new: an old stroke there was moved, not kept in place.
        guard !newKeys[next...].contains(where: oldSet.contains) else { return nil }
        return Change(survivor: survivor, removedCount: oldStrokes.count - next, added: next..<newKeys.count)
    }

    /// Checks one eraser stroke's change, from the drawing when the Pencil touched down (`old`) to now (`new`).
    /// Strokes added at the end since then (a pen stroke PencilKit finished late) are kept as they are.
    /// Returns nil when nothing needs putting back, and whenever the answer isn't certain: the change altered
    /// strokes or added them among the old ones, strokes can't be told apart, the path isn't clear, or every
    /// removed stroke was within reach of the path.
    static func check(old: PKDrawing, new: PKDrawing, trace: EraserTrace) -> Verdict? {
        let oldStrokes = old.strokes, newStrokes = new.strokes
        guard let change = change(old: oldStrokes, new: newStrokes) else { return nil }
        return check(old: oldStrokes, new: newStrokes, change: change, trace: trace)
    }

    /// The same, for a `change` already worked out from these strokes.
    static func check(old oldStrokes: [PKStroke], new newStrokes: [PKStroke], change: Change,
                      trace: EraserTrace) -> Verdict? {
        guard trace.isClear, !trace.isEmpty, change.removedCount > 0 else { return nil }
        let pathIndex = EraserPathIndex(trace.path)
        var removed: [PKStroke] = []
        var stray: [PKStroke] = []
        var strokes: [PKStroke] = []
        for index in oldStrokes.indices {
            if let kept = change.survivor[index] {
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
        strokes += newStrokes[change.added]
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
}
