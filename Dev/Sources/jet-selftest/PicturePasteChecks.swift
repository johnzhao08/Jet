import AppKit
import Foundation
import PencilKit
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
    model.pictureAdded = { [weak view, weak model] before in
        guard let view, let model else { return }
        view.recordImages(from: before, to: model.images, name: "Insert Picture")
    }
    let page = CGRect(x: 0, y: 0, width: InkDocument.pageWidth, height: .infinity)
    view.pasteTarget = PicturePasteTarget(session: session, place: { path, pixels, point, bounds in
        model.addPicture(path, pixelSize: pixels, at: point, within: bounds)
        model.saveNow()
    }, bounds: { _ in page })

    let pasteboard = NSPasteboard(name: NSPasteboard.Name("jet-selftest-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let spot = CGPoint(x: 300, y: 400)

    pasteboard.clearContents()
    pasteboard.setString("just words", forType: .string)
    expect(!view.pastePictures(from: pasteboard, at: spot) && model.images.isEmpty, "copied text pastes nothing")

    pasteboard.clearContents()
    pasteboard.setData(bitmap.tiffRepresentation, forType: .tiff)
    pasteboard.setData(png, forType: .png)
    expect(view.pastePictures(from: pasteboard, at: spot), "copied image data pastes")
    let pasted = model.images.first
    expect(model.images.count == 1 && pasted?.frame == CGRect(x: 250, y: 375, width: 100, height: 50), "…centred where it was asked for")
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
    expect(view.pastePictures(from: pasteboard, at: spot) && model.images.count == 3, "copied image files paste, others are left out")
    view.undoLast()
    expect(model.images.count == 1, "…as one undoable change")

    // A drop places its picture without the surface, so its undo comes through the model.
    model.addPicture("Attachments/Dropped.png", pixelSize: CGSize(width: 200, height: 100), at: spot, within: page)
    view.undoLast()
    expect(model.images == [pasted].compactMap { $0 }, "undo takes a dropped picture off, not the one pasted before it")
    view.redoLast()
    expect(model.images.count == 2, "…and redo puts it back")
    view.undoLast()

    pasteboard.clearContents()
    pasteboard.writeObjects([other as NSURL])
    pasteboard.addTypes([.tiff], owner: nil)
    pasteboard.setData(bitmap.tiffRepresentation, forType: .tiff)
    expect(!view.pastePictures(from: pasteboard, at: spot) && model.images.count == 1, "a copied PDF file doesn't paste its icon")
}
