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
    session.scrollMemory(for: "Docs/C.pdf").save(310)
    expect(session.pdfScroll["Docs/C.pdf"] == 310, "an unrelated rename does not stop other views saving")

    _ = session.move("Docs", into: "Elsewhere") // Docs does not exist there yet
    try fm.createDirectory(at: vault.appendingPathComponent("Moved"), withIntermediateDirectories: true)
    let moved = session.move("Docs", into: "Moved")
    expect(moved == "Moved/Docs" && session.pdfScroll["Moved/Docs/B.pdf"] == 900 && session.pdfScroll["Docs/B.pdf"] == nil,
           "moving a folder carries the positions of the PDFs in it")

    session.delete("Moved/Docs")
    expect(session.pdfScroll["Moved/Docs/B.pdf"] == nil && session.pdfScroll["Moved/Docs/C.pdf"] == nil,
           "deleting a folder forgets its PDFs' positions")
    expect(session.pdfScroll["Renamed.pdf"] == 700, "other positions stay")
    session.delete("Renamed.pdf")
    expect(session.pdfScroll.isEmpty, "deleting a PDF forgets its position")
    let saved = UserDefaults.standard.dictionary(forKey: "vault.\(session.ref.id.uuidString).pdfScroll")
    expect(saved?.isEmpty == true, "the device's saved positions are updated too")
}
