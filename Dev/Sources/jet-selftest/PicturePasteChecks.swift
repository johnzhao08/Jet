import AppKit
import Foundation
import PencilKit
import SwiftUI
@testable import JetKit

/// Pasting copied pictures onto a handwritten page on the Mac, through the real writing surface and a
/// private pasteboard (the user's clipboard is left alone).
@MainActor
func checkPicturePaste(work: URL) throws {
    print("Pasting pictures onto a handwritten page")
    expect(PicturePaste.pictureType(in: ["public.tiff", "public.png"]) == "public.png", "a screenshot is read as PNG, not TIFF")
    expect(PicturePaste.pictureType(in: ["public.utf8-plain-text", "public.url"]) == nil, "text and links aren't pictures")
    expect(PicturePaste.carriesInk([PKAppleDrawingTypeIdentifier as String, "public.png"]), "copied handwriting is ink, not a picture")

    let context = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
    let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
    let png = bitmap.representation(using: .png, properties: [:])!

    let vault = work.appendingPathComponent("paste-vault")
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    let session = VaultSession(ref: VaultRef(name: "Paste", location: vault.path))
    let url = vault.appendingPathComponent("Page.ink")
    try InkDocument(paper: .lined, drawing: Data()).encoded().write(to: url)
    let model = InkNoteModel(url: url)
    let view = InkSurfaceView(model: model)
    view.configure(scale: 1, origin: .zero, tool: .pen, swatch: .black, thickness: .medium, dark: false, generation: model.generation)
    model.pictureAdded = { [weak view] before in view?.picturesAdded(before: before, name: "Insert Picture") }
    let page = CGRect(x: 0, y: 0, width: InkDocument.pageWidth, height: .infinity)
    view.pasteTarget = PicturePasteTarget(session: session, place: { path, pixels, point, bounds in
        model.addPicture(path, pixelSize: pixels, at: point, within: bounds)
        model.saveNow()
    }, bounds: { _ in page })

    let pasteboard = NSPasteboard(name: NSPasteboard.Name("jet-selftest-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let spot = CGPoint(x: 300, y: 400)
    /// Pastes what's on the pasteboard and waits for it. False when there was nothing to paste.
    func paste() -> Bool {
        guard let pasting = view.pastePictures(from: pasteboard, at: spot) else { return false }
        waitFor(pasting)
        return true
    }

    pasteboard.clearContents()
    pasteboard.setString("just words", forType: .string)
    expect(!paste() && model.images.isEmpty, "copied text pastes nothing")

    pasteboard.clearContents()
    pasteboard.setData(bitmap.tiffRepresentation, forType: .tiff)
    pasteboard.setData(png, forType: .png)
    expect(paste(), "copied image data pastes")
    let pasted = model.images.first
    expect(model.images.count == 1 && pasted?.frame == CGRect(x: 250, y: 375, width: 100, height: 50), "…centred where it was asked for")
    expect((view.accessibilityValue() as? String)?.contains("picture selected") == true, "…and selected, to be put in place")
    expect(pasted.flatMap { try? Data(contentsOf: vault.appendingPathComponent($0.path)) } == png, "…its bytes are kept in the vault")
    let saved = try Data(contentsOf: url)
    expect(InkDocument.decode(saved)?.images?.count == 1, "…and it is saved in the note")
    view.undoLast()
    expect(model.images.isEmpty && model.canRedo, "undo takes the picture off")
    view.redoLast()
    expect(model.images == [pasted].compactMap { $0 }, "…and redo puts it back")

    let first = work.appendingPathComponent("First.png"), second = work.appendingPathComponent("Second.png")
    let other = work.appendingPathComponent("Other.pdf")
    try png.write(to: first); try png.write(to: second); try Data("x".utf8).write(to: other)
    pasteboard.clearContents()
    pasteboard.writeObjects([first as NSURL, other as NSURL, second as NSURL])
    expect(paste() && model.images.count == 3, "copied image files paste, others are left out")
    view.undoLast()
    expect(model.images.count == 1, "…as one undoable change")

    pasteboard.clearContents()
    pasteboard.writeObjects((0..<2).map { _ in
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        return item
    })
    expect(paste() && model.images.count == 3, "several copied pictures that aren't files all paste")
    view.undoLast()

    // A big picture takes longer to ready than a small one, but still lands first.
    let big = CGContext(data: nil, width: 4000, height: 3000, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    pasteboard.clearContents()
    pasteboard.setData(NSBitmapImageRep(cgImage: big.makeImage()!).representation(using: .png, properties: [:]), forType: .png)
    let earlier = view.pastePictures(from: pasteboard, at: spot)
    pasteboard.clearContents()
    pasteboard.setData(png, forType: .png)
    expect(paste() && model.images.count == 3 && model.images.last?.frame.width == 100, "two pastes in a row land in that order")
    if let earlier { waitFor(earlier) }
    view.undoLast(); view.undoLast()

    // A drop places its picture without the surface, so its undo comes through the model.
    model.addPicture("Attachments/Dropped.png", pixelSize: CGSize(width: 200, height: 100), at: spot, within: page)
    view.undoLast()
    expect(model.images == [pasted].compactMap { $0 }, "undo takes a dropped picture off, not the one pasted before it")
    view.redoLast()
    expect(model.images.count == 2, "…and redo puts it back")
    view.undoLast()
    model.generation += 1
    model.addPicture("Attachments/Dropped.png", pixelSize: CGSize(width: 200, height: 100), at: spot, within: page)
    view.configure(scale: 1, origin: .zero, tool: .pen, swatch: .black, thickness: .medium, dark: false, generation: model.generation)
    expect(model.canUndo, "a picture dropped just after a sync can be undone")
    view.undoLast()

    pasteboard.clearContents()
    pasteboard.writeObjects([other as NSURL])
    pasteboard.addTypes([.tiff], owner: nil)
    pasteboard.setData(bitmap.tiffRepresentation, forType: .tiff)
    expect(!paste() && model.images.count == 1, "a copied PDF file doesn't paste its icon")

    pasteboard.clearContents()
    pasteboard.setData(png, forType: .png)
    let files = try FileManager.default.contentsOfDirectory(atPath: vault.appendingPathComponent("Attachments").path).count
    let late = view.pastePictures(from: pasteboard, at: spot)
    view.viewWillMove(toWindow: nil)
    if let late { waitFor(late) }
    expect(try! FileManager.default.contentsOfDirectory(atPath: vault.appendingPathComponent("Attachments").path).count == files
           && model.images.count == 1, "a paste still loading when the note closes is dropped")

    // Command-V, with the page scrolled down.
    let scrolledURL = vault.appendingPathComponent("Scrolled.ink")
    try InkDocument(paper: .lined, drawing: Data()).encoded().write(to: scrolledURL)
    let rig = PanRig(url: scrolledURL, page: CGSize(width: 1000, height: 3000), viewport: CGSize(width: 1000, height: 600),
                     start: CGPoint(x: 0, y: 1000), tool: .hand)
    rig.surface.pasteTarget = PicturePasteTarget(session: session, place: { path, pixels, point, bounds in
        rig.model.addPicture(path, pixelSize: pixels, at: point, within: bounds)
    }, bounds: { _ in page })
    if let pasting = rig.surface.pastePictures(from: pasteboard) { waitFor(pasting) }
    expect(rig.model.images.first.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } == CGPoint(x: 500, y: 1300),
           "Command-V pastes in the middle of what's on screen")

    let slide = CGRect(x: 0, y: 24, width: 1024, height: 576)
    let tall = InkNoteModel.pictureFrame(pixelSize: CGSize(width: 1000, height: 2000), at: CGPoint(x: 512, y: 590), within: slide)
    let strip = InkNoteModel.pictureFrame(pixelSize: CGSize(width: 100, height: 2000), at: CGPoint(x: 512, y: 590), within: slide)
    expect(slide.contains(tall) && slide.contains(strip) && abs(strip.height / strip.width - 20) < 0.01,
           "a tall picture is fitted onto a short PDF page")

    checkClosedNoteIsFreed(session: session)
}

/// Runs the main loop until `task` is done.
@MainActor
private func waitFor(_ task: Task<Void, Never>) {
    var done = false
    Task { await task.value; done = true }
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
}

/// The note's callbacks must not hold on to its view, which holds the note: every closed note would stay in memory.
@MainActor
private func checkClosedNoteIsFreed(session: VaultSession) {
    weak var model: InkNoteModel?
    autoreleasepool {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        window.contentView = NSHostingView(rootView: InkNoteView(session: session, path: "Page.ink"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        func surface(in view: NSView) -> InkSurfaceView? {
            (view as? InkSurfaceView) ?? view.subviews.lazy.compactMap { surface(in: $0) }.first
        }
        model = window.contentView.flatMap(surface).flatMap { Mirror(reflecting: $0).descendant("model") as? InkNoteModel }
        expect(model != nil, "the note opens")
        window.contentView = nil
        window.close()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    expect(model == nil, "a closed note is let go of")
}
