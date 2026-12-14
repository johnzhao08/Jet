import Foundation
import PencilKit
@testable import JetKit

// The object eraser's stray stripe: strokes PencilKit erased that the Pencil never came near go back, the
// erasing it really did stays, and a stray sample in the Pencil's own path isn't trusted. Uses `expect`.

private func line(y: CGFloat, from x0: CGFloat = 0, to x1: CGFloat = 300, created: TimeInterval) -> PKStroke {
    let points = stride(from: x0, through: x1, by: 10).enumerated().map { index, x in
        PKStrokePoint(location: CGPoint(x: x, y: y), timeOffset: Double(index) * 0.01, size: CGSize(width: 3, height: 3),
                      opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
    }
    let path = PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: created))
    return PKStroke(ink: PKInk(.pen, color: .black), path: path)
}

func checkEraserGuard() {
    print("12k. The object eraser's stray stripe is put back; real erasing stays")
    // Ten lines of writing, 50 points apart.
    let lines = (1...10).map { line(y: CGFloat($0) * 50, created: TimeInterval($0)) }
    let old = PKDrawing(strokes: lines)

    // The Pencil scrubs across the second line only.
    var trace = EraserTrace()
    var time: TimeInterval = 100
    for x in stride(from: CGFloat(120), through: 180, by: 4) {
        trace.add(CGPoint(x: x, y: 100 + (x.truncatingRemainder(dividingBy: 8) == 0 ? 2 : -2)), at: time)
        time += 0.008
    }

    // PencilKit erased the second line, and a stripe straight down through lines 3 to 10.
    let swept = PKDrawing(strokes: [lines[0]])
    let verdict = EraserGuard.check(old: old, new: swept, traces: [trace])
    expect(verdict != nil, "erasing far from the Pencil is caught")
    if let verdict {
        expect(verdict.stray.count == 8 && verdict.removed.count == 9, "the 8 lines it never touched go back, of 9 erased")
        let kept = verdict.repaired.strokes
        expect(kept.count == 9 && !kept.contains { EraserGuard.same($0, lines[1]) },
               "the line the Pencil really erased stays erased")
        expect(zip(kept, [lines[0]] + lines[2...]).allSatisfy { EraserGuard.same($0, $1) },
               "the lines go back in their old order")
    }

    // Erasing only what the Pencil touched is left alone.
    expect(EraserGuard.check(old: old, new: PKDrawing(strokes: [lines[0]] + lines[2...]), traces: [trace]) == nil,
           "erasing what the Pencil touched is left alone")
    // A change that adds a stroke isn't an object eraser's.
    expect(EraserGuard.check(old: old, new: PKDrawing(strokes: lines + [line(y: 600, created: 50)]), traces: [trace]) == nil,
           "a change that adds ink is left alone")
    // Without a trace nothing is judged.
    expect(EraserGuard.check(old: old, new: swept, traces: []) == nil, "with no Pencil path nothing is put back")

    // A stray sample in the Pencil's own touches: it jumps to the bottom and straight back.
    var jumpy = EraserTrace()
    time = 200
    for x in stride(from: CGFloat(120), through: 150, by: 4) { jumpy.add(CGPoint(x: x, y: 100), at: time); time += 0.008 }
    jumpy.add(CGPoint(x: 150, y: 500), at: time); time += 0.008
    for x in stride(from: CGFloat(152), through: 180, by: 4) { jumpy.add(CGPoint(x: x, y: 100), at: time); time += 0.008 }
    expect(jumpy.jumps.count == 2 && jumpy.runs.count == 3, "a jump no hand can make splits the path")
    expect(jumpy.bounds.maxY < 120, "the lone stray sample is left out of the path")
    let jumpyVerdict = EraserGuard.check(old: old, new: swept, traces: [jumpy])
    expect(jumpyVerdict?.stray.count == 8, "the stripe to a stray sample is put back too")

    // A quick but real stroke isn't split.
    var quick = EraserTrace()
    time = 300
    for y in stride(from: CGFloat(100), through: 400, by: 12) { quick.add(CGPoint(x: 150, y: y), at: time); time += 0.004 }
    expect(quick.jumps.isEmpty && quick.runs.count == 1, "a fast real stroke stays one path")
    expect(EraserGuard.check(old: old, new: PKDrawing(strokes: [lines[0]] + lines[8...]), traces: [quick]) == nil,
           "erasing down the page along a real stroke is left alone")
}
