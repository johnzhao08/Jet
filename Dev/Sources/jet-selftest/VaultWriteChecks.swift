import AppKit
import Foundation
import UniformTypeIdentifiers
@testable import JetKit

@MainActor
func checkVaultWriteSafety(work: URL) throws {
    print("Vault writes stay inside the vault")
    let fm = FileManager.default
    let context = CGContext(data: nil, width: 20, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
    let image = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!

    // Attachments symlinked outside the vault.
    let outside = work.appendingPathComponent("write-outside")
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    let escaped = work.appendingPathComponent("write-escaped")
    try fm.createDirectory(at: escaped, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: escaped.appendingPathComponent("Attachments"), withDestinationURL: outside)
    let escapedSession = VaultSession(ref: VaultRef(name: "Escaped", location: escaped.path))
    let saved = escapedSession.addImage(image, type: .png, named: "photo")
    expect(saved == nil, "addImage refuses an Attachments folder symlinked outside the vault")
    expect((try? fm.contentsOfDirectory(atPath: outside.path))?.isEmpty == true, "nothing is written through the Attachments symlink")

    // A dangling symlink looks free to fileExists.
    let vault = work.appendingPathComponent("write-dangling")
    try fm.createDirectory(at: vault.appendingPathComponent("Attachments"), withIntermediateDirectories: true)
    let target = work.appendingPathComponent("write-target.png")
    try fm.createSymbolicLink(at: vault.appendingPathComponent("Attachments/photo.png"), withDestinationURL: target)
    let session = VaultSession(ref: VaultRef(name: "Dangling", location: vault.path))
    let path = session.addImage(image, type: .png, named: "photo")
    expect(path == "Attachments/photo 2.png", "a dangling symlink counts as a taken name")
    expect(!fm.fileExists(atPath: target.path), "the dangling symlink's target is not created")
    expect(path.map { fm.fileExists(atPath: vault.appendingPathComponent($0).path) } == true, "the image is written under its new name")

    try fm.createSymbolicLink(at: vault.appendingPathComponent("Untitled.md"), withDestinationURL: work.appendingPathComponent("write-note.md"))
    let note = session.createNote(kind: .markdown, in: "")
    expect(note == "Untitled 2.md", "a dangling symlink note name is skipped")
    expect(!fm.fileExists(atPath: work.appendingPathComponent("write-note.md").path), "no note is created outside the vault")
}
