import AppKit
import SwiftUI
@testable import JetKit

// Moving and resizing pictures on the Mac: real NSEvents through a real off-screen window to the real
// writing surface (see PanRig in InkHandChecks), then on the pages as SwiftUI draws them, note and PDF.
// Uses `expect` from main.swift.

@MainActor
func checkPictureDrag(work: URL) throws {
    print("Moving and resizing pictures on the Mac")
    let page = CGRect(x: 0, y: 0, width: 800, height: 2000)
    let start = CGRect(x: 100, y: 100, width: 200, height: 100)
    let limits = PictureLimits(area: page)
    expect(limits.keeping(start.offsetBy(dx: -900, dy: -900)).origin == CGPoint(x: -160, y: 0)
           && limits.keeping(start.offsetBy(dx: 5000, dy: 5000)).origin == CGPoint(x: 760, y: 1960),
           "a picture can't be dragged out of reach")
    func opposite(_ corner: PictureCorner, of frame: CGRect) -> CGPoint {
        CGPoint(x: corner.direction.dx < 0 ? frame.maxX : frame.minX, y: corner.direction.dy < 0 ? frame.maxY : frame.minY)
    }
    expect(PictureCorner.allCases.allSatisfy { corner in
        let way = corner.direction
        let bigger = limits.resizing(start, corner: corner, dx: 40 * way.dx, dy: 20 * way.dy)
        return bigger.size == CGSize(width: 240, height: 120) && opposite(corner, of: bigger) == opposite(corner, of: start)
    }, "each corner resizes in proportion, away from the opposite one")
    expect(limits.resizing(start, corner: .bottomRight, dx: -40, dy: 0).width < 190
           && limits.resizing(start, corner: .bottomRight, dx: 0, dy: -40).width < 190, "dragging straight in or straight up shrinks it too")
    expect(limits.resizing(start, corner: .bottomRight, dx: -900, dy: -900).size == CGSize(width: 40, height: 20),
           "a picture can't be shrunk to nothing")
    let narrow = CGRect(x: 100, y: 100, width: 27, height: 540)
    expect(limits.resizing(narrow, corner: .bottomRight, dx: -5, dy: -5).size == narrow.size,
           "…and one that starts narrower doesn't jump wider")
    let high = limits.resizing(CGRect(x: 100, y: 10, width: 200, height: 100), corner: .topLeft, dx: -100, dy: -50)
    expect(abs(high.minY) < 0.01 && abs(high.height - 110) < 0.01 && abs(high.maxX - 300) < 0.01 && abs(high.maxY - 110) < 0.01,
           "at the top of the page it stops growing, and the opposite corner stays put")
    let first = CGRect(x: 0, y: 24, width: 800, height: 500), second = CGRect(x: 0, y: 548, width: 800, height: 500)
    let pdf = PictureLimits(area: CGRect(x: 0, y: 24, width: 800, height: 1024), page: { $0.y < 536 ? first : second })
    expect((500...560).allSatisfy { y in
        let kept = pdf.keeping(CGRect(x: 100, y: CGFloat(y), width: 40, height: 20))
        return first.contains(kept) || second.contains(kept)
    }, "a small picture can't be lost between two PDF pages")

    let url = work.appendingPathComponent("Picture drag.ink")
    let image = InkImage(path: "Attachments/None.png", frame: start)
    try InkDocument(paper: .lined, drawing: Data(), images: [image]).encoded().write(to: url)
    let rig = PanRig(url: url, page: page.size, viewport: CGSize(width: 800, height: 600), start: .zero, tool: .hand)
    let model = rig.model, surface = rig.surface
    var frame: CGRect? { model.images.first?.frame }
    func click(_ x: CGFloat, _ y: CGFloat) { rig.drag(.left, from: rig.windowPoint(x, y), via: []) }
    func press(_ x: CGFloat, _ y: CGFloat, to end: CGPoint) {
        rig.window.sendEvent(rig.event(.leftMouseDown, at: rig.windowPoint(x, y)))
        rig.window.sendEvent(rig.event(.leftMouseDragged, at: rig.windowPoint(end.x, end.y)))
    }
    func release(_ x: CGFloat, _ y: CGFloat) { rig.window.sendEvent(rig.event(.leftMouseUp, at: rig.windowPoint(x, y))) }

    rig.drag(.left, from: rig.windowPoint(200, 150), dx: 0, dy: -60)
    expect(frame == start && rig.offset.y == 60, "the Hand still moves the page when it starts on a picture")
    rig.drag(.left, from: rig.windowPoint(200, 90), dx: 0, dy: 60)
    click(200, 150)
    rig.drag(.left, from: rig.windowPoint(200, 150), dx: 50, dy: 30)
    expect(frame == start.offsetBy(dx: 50, dy: 30) && rig.offset.y == 0, "a clicked picture moves with the pointer, not the page")
    rig.drag(.left, from: rig.windowPoint(350, 230), dx: 100, dy: 50)
    expect(frame == CGRect(x: 150, y: 130, width: 300, height: 150), "dragging its corner resizes it")
    surface.undoLast()
    expect(frame == start.offsetBy(dx: 50, dy: 30), "undo takes back the resize")
    surface.undoLast()
    expect(frame == start && !model.canUndo, "…then the move")
    surface.redoLast(); surface.redoLast()
    expect(frame == CGRect(x: 150, y: 130, width: 300, height: 150), "…and redo does both again")
    model.saveNow()
    let saved = try Data(contentsOf: url)
    expect(InkDocument.decode(saved)?.images?.first?.frame == frame, "the note keeps where it was put")

    rig.drag(.left, from: rig.windowPoint(600, 500), dx: 0, dy: -40)
    expect(rig.offset.y == 40, "beside the picture the Hand moves the page")
    rig.drag(.left, from: rig.windowPoint(600, 460), dx: 0, dy: 40)
    click(600, 500)
    rig.drag(.left, from: rig.windowPoint(300, 200), dx: 0, dy: -40)
    expect(frame?.minY == 130 && rig.offset.y == 40, "a click beside it lets go of it")
    rig.drag(.left, from: rig.windowPoint(300, 160), dx: 0, dy: 40)

    // With a pen in hand.
    rig.select(.pen)
    rig.drag(.left, from: rig.windowPoint(200, 200), dx: 100, dy: 0)
    expect(model.drawing.strokes.count == 1 && frame?.minX == 150, "the pen writes over a picture")
    surface.undoLast()
    func menuItem(_ title: String, _ x: CGFloat, _ y: CGFloat) -> NSMenuItem? {
        surface.menu(for: rig.event(.rightMouseDown, at: rig.windowPoint(x, y)))?.items.first { $0.title == title }
    }
    expect(menuItem("Move or Resize Picture", 600, 500) == nil, "the menu offers nothing to move beside a picture")
    let item = menuItem("Move or Resize Picture", 300, 200)
    expect(item != nil, "…and Move or Resize Picture on one")
    model.addText("On top", at: CGPoint(x: 200, y: 180))
    let menu = surface.menu(for: rig.event(.rightMouseDown, at: rig.windowPoint(210, 190)))?.items.map(\.title)
    expect(menu == ["Edit Text", "Delete Text", "Move or Resize Picture"], "…also where typed text covers it (\(menu ?? []))")
    if let text = model.texts.first { model.removeText(text.id) }
    if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
    rig.drag(.left, from: rig.windowPoint(300, 200), dx: 20, dy: 0)
    expect(model.drawing.strokes.isEmpty && frame?.minX == 170, "then a drag with the pen moves it")
    click(600, 500)
    expect(model.drawing.strokes.isEmpty, "a click beside it leaves no dot")
    if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
    rig.drag(.left, from: rig.windowPoint(600, 400), via: [(650, 450), (600, 500), (550, 450), (600, 400)].map { rig.windowPoint($0.0, $0.1) })
    expect(model.drawing.strokes.count == 1, "…but a loop drawn back to where it began is kept")
    surface.undoLast()
    rig.drag(.left, from: rig.windowPoint(300, 200), dx: 20, dy: 0)
    expect(model.drawing.strokes.count == 1 && frame?.minX == 170, "…and the pen writes over it again")
    surface.undoLast()

    // Letting go, or losing the picture, in the middle of a drag.
    func key(_ character: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: rig.window.windowNumber,
                         context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)!
    }
    let escape = key("\u{1b}", 53), delete = key("\u{7f}", 51)
    rig.select(.hand)
    click(300, 200)
    press(300, 200, to: CGPoint(x: 400, y: 300))
    expect(model.movingImageID == image.id && frame?.minX == 170, "the page leaves out a picture while it is dragged")
    surface.keyDown(with: escape)
    release(400, 300)
    expect(model.movingImageID == nil && frame?.minX == 170 && model.drawing.strokes.isEmpty, "Escape puts it back")
    press(300, 200, to: CGPoint(x: 310, y: 200))
    release(330, 220)
    expect(frame?.origin == CGPoint(x: 200, y: 150), "it lands where it was let go, past the last drag event")
    surface.undoLast()
    press(300, 200, to: CGPoint(x: 400, y: 300))
    press(300, 200, to: CGPoint(x: 340, y: 200))
    release(340, 200)
    expect(model.movingImageID == nil && frame?.origin == CGPoint(x: 210, y: 130), "a press that never ended doesn't block the next one")
    surface.undoLast()
    rig.select(.pen)
    rig.drag(.left, from: rig.windowPoint(600, 400), dx: 60, dy: 0)
    rig.select(.eraser)
    press(630, 380, to: CGPoint(x: 630, y: 420))
    let erased = model.drawing.strokes.isEmpty
    click(700, 550)
    surface.undoLast()
    expect(erased && model.drawing.strokes.count == 1, "…and what it erased can be undone")
    rig.select(.pen)
    rig.drag(.left, from: rig.windowPoint(600, 480), dx: 60, dy: 0)
    let both = model.drawing
    rig.select(.eraser)
    press(630, 380, to: CGPoint(x: 630, y: 420))
    surface.undoManager?.undo()  // as the Edit menu does
    click(700, 550)
    expect(model.drawing.strokes.count == 1 && model.canRedo, "…also with an undo before the next press")
    surface.redoLast()
    expect(model.drawing == both, "…which redo then takes back")
    surface.undoLast(); surface.undoLast()
    expect(model.drawing.strokes.isEmpty, "…and undo goes on from there")
    model.textsEdited = { [weak surface, weak model] before, name in
        guard let surface, let model else { return }
        surface.recordTexts(from: before, to: model.texts, name: name)
    }
    model.addText("Move me", at: CGPoint(x: 500, y: 400))
    let text = model.texts[0]
    rig.select(.text)
    press(CGFloat(text.x) + 10, CGFloat(text.y) + 10, to: CGPoint(x: 600, y: 500))
    let moved = model.texts[0].origin != text.origin
    rig.select(.hand)
    click(700, 550)
    surface.undoLast()
    expect(moved && model.texts == [text], "…and so can the text it moved")
    rig.select(.text)
    press(CGFloat(text.x) + 10, CGFloat(text.y) + 10, to: CGPoint(x: 600, y: 500))
    surface.undoManager?.undo()
    rig.select(.hand)
    click(700, 550)
    expect(model.texts.isEmpty && model.canRedo, "…and an undo before the next press isn't undone by it")
    click(300, 200)
    surface.keyDown(with: key("\u{7f}", 51, .command))
    expect(model.images.count == 1, "Command-Delete leaves it alone")
    press(300, 200, to: CGPoint(x: 400, y: 300))
    surface.keyDown(with: delete)
    release(400, 300)
    expect(model.images.isEmpty && model.movingImageID == nil, "Delete takes the selected picture off, even mid-drag")
    surface.undoLast()
    expect(frame?.minX == 170, "…and undo puts it back where it was")
    surface.keyDown(with: delete)
    expect(model.images.count == 1, "Delete does nothing with no picture selected")
    click(300, 200)
    model.saveNow()
    press(300, 200, to: CGPoint(x: 400, y: 300))
    let reloaded = InkImage(id: image.id, path: image.path, frame: CGRect(x: 10, y: 20, width: 200, height: 100))
    try InkDocument(paper: .lined, drawing: Data(), images: [reloaded]).encoded().write(to: url)
    model.reloadIfChangedOnDisk()
    release(400, 300)
    expect(model.movingImageID == nil && model.images == [reloaded], "a sync in the middle of a drag wins over it")

    try checkPictureDragOnPages(work: work)
}

/// The pages as the app draws them: the moved picture is drawn in its new place and gone from the old one.
@MainActor
private func checkPictureDragOnPages(work: URL) throws {
    let vault = work.appendingPathComponent("picture-drag-vault")
    try FileManager.default.createDirectory(at: vault.appendingPathComponent("Attachments"), withIntermediateDirectories: true)
    let context = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 150, width: 400, height: 50))
    try NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        .write(to: vault.appendingPathComponent("Attachments/Blue.png"))
    let session = VaultSession(ref: VaultRef(name: "Drag", location: vault.path))

    let pdfURL = work.appendingPathComponent("Blank.pdf")
    var box = CGRect(x: 0, y: 0, width: 600, height: 800)
    let writer = CGContext(pdfURL as CFURL, mediaBox: &box, nil)!
    writer.beginPDFPage(nil)
    // A link across the top of the page, under the picture, to further down.
    writer.addDestination("below" as CFString, at: CGPoint(x: 0, y: 500))
    writer.setDestination("below" as CFString, for: CGRect(x: 0, y: 600, width: 600, height: 200))
    writer.endPDFPage()
    writer.closePDF()
    let pages = PDFPages(url: pdfURL)

    for (name, pdf) in [("a note", nil), ("a PDF", pages)] as [(String, PDFPages?)] {
        let url = vault.appendingPathComponent(pdf == nil ? "Drag.ink" : "Drag PDF.ink")
        let first = CGRect(x: 100, y: 100, width: 200, height: 100)
        try InkDocument(paper: .blank, drawing: Data(), images: [InkImage(path: "Attachments/Blue.png", frame: first)]).encoded().write(to: url)
        let model = InkNoteModel(url: url)
        let size = CGSize(width: InkDocument.pageWidth + 32, height: 600)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: PictureDragHost(model: model, session: session, pdf: pdf).environment(\.colorScheme, .light))
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        func settle(_ seconds: TimeInterval = 0.5) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        settle()
        func surface(in view: NSView) -> InkSurfaceView? {
            (view as? InkSurfaceView) ?? view.subviews.lazy.compactMap { surface(in: $0) }.first
        }
        guard let surface = surface(in: host) else { expect(false, "\(name) shows its writing surface"); continue }
        let origin = pdf == nil ? CGPoint.zero : CGPoint(x: 0, y: PDFPages.gap)
        let scale = model.currentZoom
        /// A page point in the window.
        func at(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            surface.convert(CGPoint(x: (x - origin.x) * scale, y: (y - origin.y) * scale), to: nil)
        }
        func isBlue(_ x: CGFloat, _ y: CGFloat) -> Bool {
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let pixels = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let point = at(x, y)
            guard let color = bitmap.colorAt(x: Int(point.x * pixels), y: Int((host.bounds.height - point.y) * pixels))?
                .usingColorSpace(.sRGB) else { return false }
            return color.blueComponent > 0.7 && color.redComponent < 0.4
        }
        func snapshot(_ label: String) {
            guard let folder = ProcessInfo.processInfo.environment["JET_SELFTEST_SNAPSHOTS"],
                  let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(url.lastPathComponent)-\(label).png"))
        }
        var clock: TimeInterval = 1000
        func send(_ type: NSEvent.EventType, _ point: NSPoint, _ modifiers: NSEvent.ModifierFlags = []) {
            clock += 0.01
            window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: clock,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                pressure: type == .leftMouseUp ? 0 : 1)!)
        }
        expect(isBlue(200, 170), "\(name) shows its picture")
        func scrolled() -> CGFloat { surface.enclosingScrollView?.contentView.bounds.minY ?? 0 }
        if pdf != nil {
            send(.leftMouseDown, at(600, 150)); send(.leftMouseUp, at(600, 150))
            expect(scrolled() > 100, "…over a link, which a click beside the picture follows")
            surface.enclosingScrollView?.contentView.scroll(to: .zero)
            settle(0.1)
        }
        send(.leftMouseDown, at(200, 150)); send(.leftMouseUp, at(200, 150))
        settle(0.1)
        expect(scrolled() == 0 && (surface.accessibilityValue() as? String)?.contains("picture selected") == true, "…and a click on it selects it")
        snapshot("selected")
        if pdf != nil {
            send(.leftMouseDown, at(200, 150), .command); send(.leftMouseUp, at(200, 150), .command)
            expect(scrolled() > 100 && (surface.accessibilityValue() as? String)?.contains("picture selected") == false,
                   "…while Command-click there follows the link, and lets go of the picture")
            surface.enclosingScrollView?.contentView.scroll(to: .zero)
            settle(0.1)
            send(.leftMouseDown, at(200, 150)); send(.leftMouseUp, at(200, 150))
        }
        send(.leftMouseDown, at(200, 150)); send(.leftMouseDragged, at(300, 200)); send(.leftMouseDragged, at(500, 300))
        settle()
        snapshot("dragging")
        expect(isBlue(500, 320) && !isBlue(200, 170), "…only under the pointer while it is dragged")
        send(.leftMouseUp, at(500, 300))
        settle()
        snapshot("moved")
        expect(isBlue(500, 320) && !isBlue(200, 170), "…and only in its new place once dropped")
        surface.undoLast()
        settle()
        expect(isBlue(200, 170) && !isBlue(500, 320), "…and back where it was after undo")
    }
}

private struct PictureDragHost: View {
    let model: InkNoteModel
    let session: VaultSession
    let pdf: PDFPages?

    var body: some View {
        let _ = model.revision
        let place: PicturePlacement = { model.addPicture($0, pixelSize: $1, at: $2, within: $3) }
        if let pdf {
            PDFPagesView(pages: pdf, drawing: model.drawing, images: model.images, root: session.root,
                         generation: model.generation, session: session, place: place, writer: model)
        } else {
            InkPagesView(drawing: model.drawing, images: model.images, root: session.root, paper: model.paper,
                         generation: model.generation, session: session, place: place, writer: model)
        }
    }
}
