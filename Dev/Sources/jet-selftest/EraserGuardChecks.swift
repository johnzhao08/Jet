import Foundation
import PencilKit
@testable import JetKit

// The object eraser's stray stripe: strokes PencilKit erased that the Pencil never came near go back, the
// erasing it really did stays, and nothing is changed when the Pencil's own path isn't clear. Uses `expect`.

private func line(y: CGFloat, from x0: CGFloat = 0, to x1: CGFloat = 300, created: TimeInterval,
                  width: CGFloat = 3, transform: CGAffineTransform = .identity) -> PKStroke {
    let points = stride(from: x0, through: x1, by: 10).enumerated().map { index, x in
        PKStrokePoint(location: CGPoint(x: x, y: y), timeOffset: Double(index) * 0.01, size: CGSize(width: width, height: width),
                      opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
    }
    let path = PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: created))
    return PKStroke(ink: PKInk(.pen, color: .black), path: path, transform: transform)
}

/// A trace at `zoom`: page points, with screen points `zoom` times as far apart.
private func trace(_ points: [CGPoint], zoom: CGFloat = 1, every seconds: TimeInterval = 0.008) -> EraserTrace {
    var trace = EraserTrace()
    for (index, point) in points.enumerated() {
        trace.add(page: point, screen: CGPoint(x: point.x * zoom, y: point.y * zoom), at: 100 + Double(index) * seconds)
    }
    return trace
}

func checkEraserGuard() {
    print("12k. The object eraser's stray stripe is put back; real erasing stays")
    // Ten lines of writing, 50 points apart.
    let lines = (1...10).map { line(y: CGFloat($0) * 50, created: TimeInterval($0)) }
    let old = PKDrawing(strokes: lines)
    func same(_ a: [PKStroke], _ b: [PKStroke]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { EraserGuard.StrokeKey($0) == EraserGuard.StrokeKey($1) }
    }

    // The Pencil scrubs across the second line only.
    let scrub = trace(stride(from: CGFloat(120), through: 180, by: 4).map { CGPoint(x: $0, y: 100) })
    // PencilKit erased the second line, and a stripe straight down through lines 3 to 10.
    let swept = PKDrawing(strokes: [lines[0]])
    let verdict = EraserGuard.check(old: old, new: swept, trace: scrub)
    expect(verdict != nil, "erasing far from the Pencil is caught")
    if let verdict {
        expect(verdict.stray.count == 8 && verdict.removed.count == 9, "the 8 lines it never touched go back, of 9 erased")
        expect(same(verdict.repaired.strokes, [lines[0]] + lines[2...]),
               "the line the Pencil really erased stays erased, and the rest go back in order")
    }
    expect(EraserGuard.check(old: old, new: PKDrawing(strokes: [lines[0]] + lines[2...]), trace: scrub) == nil,
           "erasing what the Pencil touched is left alone")
    expect(EraserGuard.check(old: old, new: PKDrawing(strokes: lines + [line(y: 600, created: 50)]), trace: scrub) == nil,
           "a change that adds ink is left alone")
    expect(EraserGuard.check(old: old, new: swept, trace: EraserTrace()) == nil, "with no Pencil path nothing is put back")

    // A quick switch from pen to eraser: PencilKit finishes the pen stroke only after the eraser touched down,
    // so it is in the page but not in the snapshot. The stripe still goes back, and the pen stroke stays.
    let late = line(y: 700, created: 60)
    let racing = EraserGuard.check(old: old, new: PKDrawing(strokes: [lines[0], late]), trace: scrub)
    expect(racing?.stray.count == 8 && racing?.removed.count == 9, "a stripe is caught when a pen stroke lands late")
    if let racing {
        expect(same(racing.repaired.strokes, [lines[0]] + lines[2...] + [late]),
               "the stripe goes back in order, and the late pen stroke stays at the end")
    }
    let inserted = PKDrawing(strokes: [lines[0], late] + lines[2...])
    expect(EraserGuard.change(old: old.strokes, new: inserted.strokes) == nil,
           "a stroke added among the old ones is not a late pen stroke")
    expect(EraserGuard.check(old: old, new: inserted, trace: scrub) == nil, "and such a page is left alone")
    let moved = PKDrawing(strokes: [lines[0]] + lines[2...] + [lines[1]])
    expect(EraserGuard.change(old: old.strokes, new: moved.strokes) == nil, "an old stroke moved to the end is no addition")
    if let added = EraserGuard.change(old: old.strokes, new: (lines + [late]).map { $0 }) {
        expect(added.removedCount == 0 && added.added == 10..<11, "a pen stroke added at the end is only an addition")
    } else {
        expect(false, "a pen stroke added at the end is understood")
    }

    // A lone stray sample in the Pencil's own touches: off to the bottom and straight back.
    let jumpy = trace(stride(from: CGFloat(120), through: 150, by: 4).map { CGPoint(x: $0, y: 100) }
        + [CGPoint(x: 150, y: 500)] + stride(from: CGFloat(152), through: 180, by: 4).map { CGPoint(x: $0, y: 100) })
    expect(jumpy.jumps.count == 2 && jumpy.runCount == 3 && jumpy.isClear, "a lone stray sample is recognised")
    expect(jumpy.bounds.maxY < 120, "and left out of the path")
    expect(EraserGuard.check(old: old, new: swept, trace: jumpy)?.stray.count == 8, "the stripe to it is put back too")

    // The hand's path is joined again across a stray sample: zoomed out, a line crossed between the two real
    // samples on either side of it counts as touched.
    let gap = trace([CGPoint(x: 150, y: 0), CGPoint(x: 150, y: 500), CGPoint(x: 150, y: 100)], zoom: 0.25)
    expect(gap.isClear && gap.jumps.count == 2, "a stray sample zoomed out is recognised")
    expect(EraserGuard.touched(line(y: 50, created: 88), by: EraserPathIndex(gap.path)),
           "a line crossed between the real samples on either side of it counts as touched")

    // Jumps that can't be explained leave the page alone.
    let away = trace(stride(from: CGFloat(120), through: 150, by: 4).map { CGPoint(x: $0, y: 100) } + [CGPoint(x: 150, y: 500)])
    expect(!away.isClear && EraserGuard.check(old: old, new: swept, trace: away) == nil,
           "a stray last sample makes the path unclear, and nothing is changed")
    let leap = trace([CGPoint(x: 150, y: 500)] + stride(from: CGFloat(120), through: 150, by: 4).map { CGPoint(x: $0, y: 100) })
    expect(!leap.isClear, "so does a stray first sample")

    // Fast real strokes, even zoomed out to 25%, aren't split: jumps are judged on the screen.
    let quick = trace(stride(from: CGFloat(100), through: 400, by: 12).map { CGPoint(x: 150, y: $0) }, every: 0.004)
    expect(quick.jumps.isEmpty && quick.isClear, "a fast real stroke stays one path")
    expect(EraserGuard.check(old: old, new: PKDrawing(strokes: [lines[0]] + lines[8...]), trace: quick) == nil,
           "erasing down the page along a real stroke is left alone")
    let zoomedOut = trace([CGPoint(x: 0, y: 100), CGPoint(x: 64, y: 100), CGPoint(x: 66, y: 100)], zoom: 0.25, every: 0.004)
    expect(zoomedOut.jumps.isEmpty, "at 25% zoom a quick move on the page is no jump")
    let short = line(y: 100, from: 0, to: 4, created: 99)
    expect(EraserGuard.touched(short, by: EraserPathIndex(zoomedOut.path)),
           "and a short stroke under its first sample counts as touched")

    // A wide stroke scaled up is touched anywhere within its drawn width.
    let wide = line(y: 20, from: 0, to: 20, created: 77, width: 30, transform: CGAffineTransform(scaleX: 5, y: 5))
    let nearEdge = trace([CGPoint(x: 50, y: 150), CGPoint(x: 52, y: 150)])
    expect(EraserGuard.touched(wide, by: EraserPathIndex(nearEdge.path)),
           "a scaled-up wide stroke counts its scaled width")

    // A long eraser stroke over a full page is judged quickly: 150 long lines, a four-second trace down their
    // right ends.
    let page = PKDrawing(strokes: (1...150).map { line(y: CGFloat($0) * 12, from: 0, to: 1500, created: 1000 + Double($0)) })
    var down: [CGPoint] = []
    for step in 0..<500 { down.append(CGPoint(x: 1490 + CGFloat(step % 2) * 4, y: CGFloat(step) * 3.6)) }
    let long = trace(down)
    let started = Date()
    _ = EraserGuard.check(old: page, new: PKDrawing(strokes: []), trace: long)
    let seconds = Date().timeIntervalSince(started)
    expect(seconds < 0.1, "a long stroke over a full page is judged in \(Int(seconds * 1000)) ms (under 100)")

    // Strokes that can't be told apart leave the page alone.
    let twin = line(y: 100, created: 2)
    let twins = PKDrawing(strokes: [lines[0], lines[1], twin] + lines[2...])
    expect(EraserGuard.check(old: twins, new: PKDrawing(strokes: [lines[0]]), trace: scrub) == nil,
           "look-alike strokes make it leave the page alone")
}
