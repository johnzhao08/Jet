import Foundation
@testable import JetKit

@MainActor
func checkPDFScrollMemory(work: URL) throws {
    print("PDF scroll positions follow renames and deletes")
    let fm = FileManager.default
    let vault = work.appendingPathComponent("scroll-vault")
    try fm.createDirectory(at: vault.appendingPathComponent("Docs"), withIntermediateDirectories: true)
    for name in ["A.pdf", "Docs/B.pdf", "Docs/C.pdf"] { try Data("x".utf8).write(to: vault.appendingPathComponent(name)) }
    let session = VaultSession(ref: VaultRef(name: "Scroll", location: vault.path))
    defer {
        // Nothing of this session stays in the device's defaults.
        let prefix = "vault.\(session.ref.id.uuidString)."
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    let open = session.scrollMemory(for: "A.pdf")
    open.save(500)
    expect(session.pdfScroll["A.pdf"] == 500, "a position is kept for the PDF's path")
    session.setPDFScroll(900, for: "Docs/B.pdf")
    session.setPDFScroll(300, for: "Docs/C.pdf")

    session.rename("A.pdf", to: "Renamed")
    expect(session.pdfScroll["Renamed.pdf"] == 500 && session.pdfScroll["A.pdf"] == nil, "a rename carries the position to the new path")
    open.save(120)
    expect(session.pdfScroll["A.pdf"] == nil && session.pdfScroll["Renamed.pdf"] == 500,
           "the old view's final save after a rename is dropped")
    session.scrollMemory(for: "Renamed.pdf").save(700)
    expect(session.pdfScroll["Renamed.pdf"] == 700, "a view of the new path saves normally")

    // A handle made before an unrelated rename keeps working after it.
    let held = session.scrollMemory(for: "Docs/C.pdf")
    session.rename("Docs/B.pdf", to: "B2")
    held.save(310)
    expect(session.pdfScroll["Docs/C.pdf"] == 310 && session.pdfScroll["Docs/B2.pdf"] == 900,
           "a handle held across an unrelated rename still saves, and the rename carried its own position")
    session.rename("Docs/B2.pdf", to: "B")

    // A -> B -> A: the stale handle stays dead, a fresh one works.
    let before = session.scrollMemory(for: "Renamed.pdf")
    session.rename("Renamed.pdf", to: "Again")
    session.rename("Again.pdf", to: "Renamed")
    before.save(40)
    expect(session.pdfScroll["Renamed.pdf"] == 700, "a handle from before A to B to A stays dropped")
    session.scrollMemory(for: "Renamed.pdf").save(710)
    expect(session.pdfScroll["Renamed.pdf"] == 710, "a fresh handle after A to B to A saves")

    // A saved position is written shortly after, or at once on a flush, and a new session reads it back.
    session.setPDFScroll(333, for: "Renamed.pdf")
    session.flushEditors()
    let reopened = VaultSession(ref: session.ref)
    expect(reopened.pdfScroll["Renamed.pdf"] == 333, "a flushed position is there in a new session")

    _ = session.move("Docs", into: "Elsewhere") // Docs does not exist there yet
    try fm.createDirectory(at: vault.appendingPathComponent("Moved"), withIntermediateDirectories: true)
    let moved = session.move("Docs", into: "Moved")
    expect(moved == "Moved/Docs" && session.pdfScroll["Moved/Docs/B.pdf"] == 900 && session.pdfScroll["Docs/B.pdf"] == nil,
           "moving a folder carries the positions of the PDFs in it")

    session.delete("Moved/Docs")
    expect(session.pdfScroll["Moved/Docs/B.pdf"] == nil && session.pdfScroll["Moved/Docs/C.pdf"] == nil,
           "deleting a folder forgets its PDFs' positions")
    expect(session.pdfScroll["Renamed.pdf"] == 333, "other positions stay")
    session.delete("Renamed.pdf")
    expect(session.pdfScroll.isEmpty, "deleting a PDF forgets its position")

    let saved = UserDefaults.standard.dictionary(forKey: "vault.\(session.ref.id.uuidString).pdfScroll")
    expect(saved?.isEmpty == true, "the device's saved positions are updated too")

    // A delete that only partly worked forgets what is confirmed gone.
    try fm.createDirectory(at: vault.appendingPathComponent("Part"), withIntermediateDirectories: true)
    for name in ["Part/Gone.pdf", "Part/Stays.pdf"] { try Data("x".utf8).write(to: vault.appendingPathComponent(name)) }
    session.setPDFScroll(11, for: "Part/Gone.pdf")
    session.setPDFScroll(22, for: "Part/Stays.pdf")
    try fm.removeItem(at: vault.appendingPathComponent("Part/Gone.pdf"))
    let realRemove = VaultSession.removeItem
    VaultSession.removeItem = { _ in throw CocoaError(.fileWriteNoPermission) }
    session.delete("Part")
    VaultSession.removeItem = realRemove
    expect(session.pdfScroll["Part/Gone.pdf"] == nil && session.pdfScroll["Part/Stays.pdf"] == 22,
           "a failed folder delete forgets only the PDFs that are gone")
}
