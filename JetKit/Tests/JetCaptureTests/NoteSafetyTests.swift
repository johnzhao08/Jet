import PencilKit
import XCTest
@testable import JetKit

final class NoteSafetyTests: XCTestCase {
    private var recoveryBase: URL!
    private var savedRecoveryBase: URL!

    override func setUp() {
        savedRecoveryBase = NoteRecovery.baseDirectory
        recoveryBase = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString)")
        NoteRecovery.baseDirectory = recoveryBase
    }

    override func tearDown() {
        NoteRecovery.baseDirectory = savedRecoveryBase
        try? FileManager.default.removeItem(at: recoveryBase)
    }

    private func recoveryFiles() -> [String] {
        let all = FileManager.default.enumerator(atPath: recoveryBase.path)?.allObjects as? [String] ?? []
        return all.filter { $0.hasSuffix(".jetrecovery") }
    }

    private let testVault = UUID()

    private func loc(_ root: URL, _ name: String, vault: UUID? = nil) -> NoteLocation {
        NoteLocation(vaultID: vault ?? testVault, root: root, relativePath: name)
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    @MainActor
    func testDamagedInkStaysByteIdenticalAfterEditAttempt() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Damaged.ink")
            for bytes in [Data("{".utf8), InkDocument(drawing: Data("broken drawing".utf8)).encoded()] {
                try bytes.write(to: url)
                let note = InkNoteModel(url: url)
                XCTAssertTrue(note.isReadOnly)
                XCTAssertNil(note.addText("attempted change", at: .zero))
                note.paper = .grid
                XCTAssertEqual(note.paper, .lined)
                note.saveNow()
                XCTAssertEqual(try Data(contentsOf: url), bytes)
                XCTAssertNil(InkMerge.merge(base: nil, ours: bytes, theirs: InkDocument().encoded()))
            }
        }
    }

    @MainActor
    func testDamagedInkEntriesLeaveOtherTextAndImagesVisible() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Partial.ink")
            let text = InkText(id: "text", text: "Recover this", origin: .zero, width: 160)
            let image = InkImage(id: "image", path: "photo.png", frame: CGRect(x: 20, y: 20, width: 100, height: 100))
            let valid = InkDocument(images: [image], texts: [text]).encoded()
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
            for field in ["texts", "images"] {
                json[field] = [NSNull(), ["id": "broken"]] + (try XCTUnwrap(json[field] as? [Any]))
            }
            let bytes = try JSONSerialization.data(withJSONObject: json)
            try bytes.write(to: url)
            let note = InkNoteModel(url: url)
            XCTAssertTrue(note.isReadOnly)
            XCTAssertEqual(note.texts, [text])
            XCTAssertEqual(note.images, [image])
            XCTAssertNil(InkDocument.decode(bytes))
            note.updateText(text.id, to: "Edited")
            note.saveNow()
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    @MainActor
    func testLegacyTextConvertsToUTF8OnlyAfterEditing() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Legacy.txt")
            for (source, encoding) in [("Crème brûlée", String.Encoding.isoLatin1), ("Café •", .windowsCP1252), ("書いた note", .utf16)] {
                let bytes = try XCTUnwrap(source.data(using: encoding))
                try bytes.write(to: url)
                let note = MarkdownNoteModel(url: url)
                XCTAssertFalse(note.isReadOnly)
                XCTAssertEqual(note.text, source)
                note.saveNow()
                XCTAssertEqual(try Data(contentsOf: url), bytes)
                note.text += " edited"
                note.saveNow()
                XCTAssertEqual(try Data(contentsOf: url), Data("\(source) edited".utf8))
            }
        }
    }

    @MainActor
    func testUndecodableTextStaysByteIdenticalAfterEditAttempt() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Binary.md")
            for bytes in [Data([0x00, 0xFF, 0x01, 0x80]), Data([0xFF, 0xFE, 0x41])] {
                try bytes.write(to: url)
                let note = MarkdownNoteModel(url: url)
                XCTAssertTrue(note.isReadOnly)
                note.text = "attempted change"
                XCTAssertEqual(note.text, "")
                note.saveNow()
                XCTAssertEqual(try Data(contentsOf: url), bytes)
            }
            let note = MarkdownNoteModel(url: url)
            try Data("Repaired".utf8).write(to: url)
            note.reloadIfChangedOnDisk()
            XCTAssertFalse(note.isReadOnly)
            XCTAssertEqual(note.text, "Repaired")
        }
    }

    @MainActor
    func testPendingTextEditKeepsBothVersionsAndSelfSaveDoesNotConflict() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            let base = Data("Before".utf8)
            let disk = Data("External version".utf8)
            try base.write(to: url)
            let note = MarkdownNoteModel(url: url)
            note.text = "Editor version"
            try disk.write(to: url)
            note.reloadIfChangedOnDisk()
            XCTAssertEqual(note.text, "Editor version")
            note.saveNow()
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let copy = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("Note (conflict ") })
            XCTAssertEqual(copy.pathExtension, "md")
            XCTAssertEqual(try Data(contentsOf: copy), disk)
            XCTAssertEqual(try Data(contentsOf: url), Data("Editor version".utf8))
            note.reloadIfChangedOnDisk()
            // Rewriting the same bytes externally changes metadata only.
            try Data("Editor version".utf8).write(to: url, options: .atomic)
            note.text += " again"
            note.saveNow()
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)), Set(files))
            XCTAssertEqual(try Data(contentsOf: url), Data("Editor version again".utf8))
        }
    }

    @MainActor
    func testPendingInkEditKeepsBothVersionsAndSelfSaveDoesNotReload() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            let note = InkNoteModel(url: url)
            XCTAssertFalse(note.isReadOnly)
            XCTAssertNoThrow(try Data().write(to: url))
            note.reloadIfChangedOnDisk()
            XCTAssertFalse(note.isReadOnly)
            let text = try XCTUnwrap(note.addText("Editor version", at: .zero))
            let disk = InkDocument(paper: .grid).encoded()
            try disk.write(to: url)
            note.reloadIfChangedOnDisk()
            note.saveNow()
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let copy = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("Note (conflict ") })
            XCTAssertEqual(copy.pathExtension, "ink")
            XCTAssertEqual(try Data(contentsOf: copy), disk)
            XCTAssertEqual(InkDocument.decode(try Data(contentsOf: url))?.texts, [text])
            let generation = note.generation
            note.reloadIfChangedOnDisk()
            note.saveNow()
            XCTAssertEqual(note.generation, generation)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)), Set(files))
        }
    }

    @MainActor
    func testInkReloadWaitsForCanvasTool() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            let note = InkNoteModel(url: url)
            note.isUsingCanvasTool = true
            try InkDocument(paper: .grid).encoded().write(to: url)
            note.reloadIfChangedOnDisk()
            XCTAssertEqual(note.paper, .lined)
            note.finishUsingCanvasTool()
            XCTAssertEqual(note.paper, .grid)
        }
    }

    private func readOnlyDirectory(_ root: URL, _ body: () throws -> Void) rethrows {
        chmod(root.path, 0o555)
        defer { chmod(root.path, 0o755) }
        try body()
    }

    @MainActor
    func testFailedTextSaveSurfacesErrorAndKeepsEdit() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url)
            note.text = "Edited"
            readOnlyDirectory(root) { note.saveNow() }
            XCTAssertNotNil(note.problem)
            XCTAssertTrue(note.hasUnsavedChanges)
            XCTAssertEqual(note.text, "Edited")
            XCTAssertEqual(try Data(contentsOf: url), Data("Before".utf8))
            note.saveNow()
            XCTAssertNil(note.problem)
            XCTAssertFalse(note.hasUnsavedChanges)
            XCTAssertEqual(try Data(contentsOf: url), Data("Edited".utf8))
        }
    }

    @MainActor
    func testFailedInkSaveSurfacesErrorAndKeepsEdit() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            let note = InkNoteModel(url: url, location: loc(root, url.lastPathComponent))
            let text = try XCTUnwrap(note.addText("Kept", at: .zero))
            readOnlyDirectory(root) { note.saveNow() }
            XCTAssertNotNil(note.problem)
            XCTAssertTrue(note.hasUnsavedChanges)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            let reopened = InkNoteModel(url: url, location: loc(root, url.lastPathComponent))
            XCTAssertTrue(reopened.texts.isEmpty)
            reopened.checkForRecovery()
            reopened.restoreRecovery()
            XCTAssertEqual(reopened.texts, [text])
            XCTAssertNil(reopened.problem)
            XCTAssertEqual(InkDocument.decode(try Data(contentsOf: url))?.texts, [text])
        }
    }

    private func newerInk(version: Int = 99) throws -> Data {
        let text = InkText(id: "t", text: "Kept", origin: .zero, width: 160)
        let valid = InkDocument(texts: [text]).encoded()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        json["version"] = version
        json["layers"] = [["kind": "future"]]
        return try JSONSerialization.data(withJSONObject: json)
    }

    @MainActor
    func testNewerInkVersionIsReadOnlyAndNeverRewritten() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Future.ink")
            let bytes = try newerInk()
            try bytes.write(to: url)
            let note = InkNoteModel(url: url)
            XCTAssertTrue(note.isReadOnly)
            XCTAssertEqual(note.texts.map(\.text), ["Kept"])
            XCTAssertNil(note.addText("attempted change", at: .zero))
            note.paper = .grid
            note.saveNow()
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertNil(InkDocument.decode(bytes))
            let ours = InkDocument(paper: .grid).encoded()
            XCTAssertNil(InkMerge.merge(base: nil, ours: ours, theirs: bytes))
            XCTAssertNil(InkMerge.merge(base: bytes, ours: ours, theirs: ours))
            let conflict = MergeConflict(path: "Future.ink", base: nil, ours: ours, theirs: bytes)
            guard case .keepBoth = SyncEngine.resolve(conflict) else { return XCTFail("expected a conflict copy") }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            // A current-version file with the same shape still edits normally.
            let current = try newerInk(version: InkDocument.supportedVersion)
            try current.write(to: url)
            XCTAssertFalse(InkNoteModel(url: url).isReadOnly)
        }
    }

    @MainActor
    func testHeldLockInOneVaultDoesNotBlockAnother() throws {
        let rootA = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let rootB = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for root in [rootA, rootB] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        }
        defer { for root in [rootA, rootB] { try? FileManager.default.removeItem(at: root) } }
        let urlA = rootA.appendingPathComponent("A.md"), urlB = rootB.appendingPathComponent("B.md")
        try Data("a".utf8).write(to: urlA)
        try Data("b".utf8).write(to: urlB)
        let a = MarkdownNoteModel(url: urlA), b = MarkdownNoteModel(url: urlB)

        let lockA = SyncEngine.workingTreeLock(for: rootA.path)
        lockA.lock()
        defer { lockA.unlock() }
        b.text = "b1"
        b.saveNow()
        XCTAssertEqual(try Data(contentsOf: urlB), Data("b1".utf8))
        XCTAssertEqual(try Data(contentsOf: urlA), Data("a".utf8))
        XCTAssertFalse(SyncEngine.workingTreeLock(for: rootB.path) === lockA)
        _ = a
    }

    // MARK: Synchronous saves

    @MainActor
    func testUndoToOriginalThenCloseLeavesOriginalOnDisk() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("A".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url)
            note.text = "B"
            note.saveNow()  // the autosave
            XCTAssertEqual(try Data(contentsOf: url), Data("B".utf8))
            note.text = "A"  // undo
            note.saveNow()  // close
            XCTAssertEqual(try Data(contentsOf: url), Data("A".utf8))
            XCTAssertFalse(note.hasUnsavedChanges)
        }
    }

    @MainActor
    func testDiskChangedBehindEditorMakesConflictCopy() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("A".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url)
            try Data("Elsewhere".utf8).write(to: url)
            note.text = "Mine"
            note.saveNow()
            XCTAssertEqual(try Data(contentsOf: url), Data("Mine".utf8))
            let copies = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("Note (") }
            XCTAssertEqual(copies.count, 1)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(copies[0])), Data("Elsewhere".utf8))
        }
    }

    // MARK: Recovery files

    @MainActor
    func testFailedSaveWritesRecoveryFileOutsideVaultAndRelaunchOffersIt() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            var note: MarkdownNoteModel? = MarkdownNoteModel(url: url, location: loc(root, url.lastPathComponent))
            note?.text = "Unsaved edit"
            readOnlyDirectory(root) { note?.saveNow() }
            XCTAssertNotNil(note?.problem)
            XCTAssertEqual(recoveryFiles().count, 1)
            XCTAssertFalse(recoveryFiles()[0].hasPrefix(root.path))
            note = nil

            // A new model (a relaunch) offers it only after checkForRecovery, and never changes the note by itself.
            let reopened = MarkdownNoteModel(url: url, location: loc(root, url.lastPathComponent))
            XCTAssertEqual(reopened.text, "Before")
            XCTAssertNil(reopened.recoveryOffer)
            reopened.checkForRecovery()
            XCTAssertNotNil(reopened.recoveryOffer)
            XCTAssertEqual(try Data(contentsOf: url), Data("Before".utf8))
            reopened.restoreRecovery()
            XCTAssertEqual(reopened.text, "Unsaved edit")
            XCTAssertFalse(reopened.hasUnsavedChanges)
            XCTAssertEqual(try Data(contentsOf: url), Data("Unsaved edit".utf8))
            XCTAssertNil(reopened.problem)
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testDiscardingRecoveryDeletesItAndKeepsNote() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, url.lastPathComponent))
            note.text = "Unsaved"
            readOnlyDirectory(root) { note.saveNow() }
            let reopened = MarkdownNoteModel(url: url, location: loc(root, url.lastPathComponent))
            reopened.checkForRecovery()
            XCTAssertNotNil(reopened.recoveryOffer)
            reopened.discardRecovery()
            XCTAssertNil(reopened.recoveryOffer)
            XCTAssertEqual(recoveryFiles().count, 0)
            XCTAssertEqual(reopened.text, "Before")
            // Discarding the in-model error does the same.
            note.discardChanges()
            XCTAssertNil(note.problem)
            XCTAssertEqual(note.text, "Before")
        }
    }

    @MainActor
    func testRevertingToSavedContentAfterFailureClearsErrorAndRecovery() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, url.lastPathComponent))
            note.text = "Edited"
            readOnlyDirectory(root) { note.saveNow() }
            XCTAssertNotNil(note.problem)
            XCTAssertEqual(recoveryFiles().count, 1)
            note.text = "Before"
            note.saveNow()
            XCTAssertNil(note.problem)
            XCTAssertFalse(note.hasUnsavedChanges)
            XCTAssertEqual(recoveryFiles().count, 0)
            XCTAssertEqual(try Data(contentsOf: url), Data("Before".utf8))
        }
    }

    @MainActor
    func testInkRecoveryKeepsInProgressTextBox() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            try InkDocument(paper: .grid).encoded().write(to: url)
            let note = InkNoteModel(url: url, location: loc(root, url.lastPathComponent))
            let onPage = try XCTUnwrap(note.addText("On the page", at: .zero))
            let draft = InkText(id: "draft", text: "Still typing", origin: CGPoint(x: 10, y: 200), width: 160)
            note.updateTextDraft(draft)
            readOnlyDirectory(root) { note.saveNow() }
            XCTAssertNotNil(note.problem)
            XCTAssertEqual(recoveryFiles().count, 1)

            let reopened = InkNoteModel(url: url, location: loc(root, url.lastPathComponent))
            XCTAssertTrue(reopened.texts.isEmpty)
            reopened.checkForRecovery()
            XCTAssertNotNil(reopened.recoveryOffer)
            reopened.restoreRecovery()
            XCTAssertEqual(reopened.texts.map(\.id), [onPage.id, "draft"])
            XCTAssertEqual(reopened.paper, .grid)
            XCTAssertEqual(InkDocument.decode(try Data(contentsOf: url))?.texts?.map(\.text), ["On the page", "Still typing"])
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    // MARK: Recovery store

    @MainActor
    func testFailedSaveWritesOneAtomicRecordAndIgnoresLeftovers() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            note.text = "Unsaved edit"
            readOnlyDirectory(root) { note.saveNow() }
            let folder = recoveryBase.appendingPathComponent(testVault.uuidString)
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            XCTAssertTrue(names[0].hasSuffix(".jetrecovery"))
            let records = NoteRecovery.records(vaultID: testVault)
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records[0].relativePath, "Note.md")
            XCTAssertEqual(records[0].content, Data("Unsaved edit".utf8))
            XCTAssertEqual(records[0].base, FileBase.of(Data("Before".utf8)))
            XCTAssertEqual(records[0].vaultID, testVault)
            XCTAssertFalse(records[0].reason.isEmpty)
            XCTAssertEqual(names[0], "\(records[0].id.uuidString).jetrecovery")

            let planted = folder.appendingPathComponent(".\(UUID().uuidString).\(UUID().uuidString).tmp")
            try Data("half".utf8).write(to: planted)
            let foreign = folder.appendingPathComponent(".x.tmp")
            try Data("keep".utf8).write(to: foreign)
            XCTAssertEqual(NoteRecovery.records(vaultID: testVault).count, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: planted.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
        }
    }

    func testLinkedRecoveryFolderIsNeitherReadNorCleaned() throws {
        let vault = UUID()
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("elsewhere-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: target) }
        let stray = target.appendingPathComponent(".foo.tmp")
        let leftover = target.appendingPathComponent(".\(UUID().uuidString).\(UUID().uuidString).tmp")
        try Data("x".utf8).write(to: stray)
        try Data("x".utf8).write(to: leftover)
        try FileManager.default.createDirectory(at: recoveryBase, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: recoveryBase.appendingPathComponent(vault.uuidString),
                                                   withDestinationURL: target)
        XCTAssertTrue(NoteRecovery.records(vaultID: vault).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftover.path))
    }

    func testLoadAndRemoveNeverEnterASymlinkedVaultFolder() throws {
        let vault = UUID()
        let record = RecoveryRecord(id: UUID(), vaultID: vault, relativePath: "A.md", base: .absent,
                                    content: Data("x".utf8), reason: "test")
        try NoteRecovery.store(record)
        let folder = recoveryBase.appendingPathComponent(vault.uuidString)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("elsewhere-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: folder, to: target)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)
        let file = target.appendingPathComponent("\(record.id.uuidString).jetrecovery")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(NoteRecovery.load(id: record.id, vaultID: vault))
        NoteRecovery.remove(id: record.id, vaultID: vault)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testStoreTightensPermissionsAndRefusesLinkedFolders() throws {
        let vault = UUID()
        let folder = recoveryBase.appendingPathComponent(vault.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        chmod(recoveryBase.path, 0o755)
        let record = RecoveryRecord(id: UUID(), vaultID: vault, relativePath: "A.md", base: .absent,
                                    content: Data("x".utf8), reason: "test")
        try NoteRecovery.store(record)
        var info = stat()
        XCTAssertEqual(lstat(folder.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(recoveryBase.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        let file = folder.appendingPathComponent("\(record.id.uuidString).jetrecovery")
        XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(info.st_uid, getuid())

        let linked = UUID()
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try FileManager.default.createSymbolicLink(at: recoveryBase.appendingPathComponent(linked.uuidString),
                                                   withDestinationURL: elsewhere)
        let other = RecoveryRecord(id: UUID(), vaultID: linked, relativePath: "A.md", base: .absent,
                                   content: Data("x".utf8), reason: "test")
        XCTAssertThrowsError(try NoteRecovery.store(other))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    func testLoadNeverFollowsASymlinkAtARecordPath() throws {
        let vault = UUID()
        let record = RecoveryRecord(id: UUID(), vaultID: vault, relativePath: "A.md", base: .absent,
                                    content: Data("x".utf8), reason: "test")
        try NoteRecovery.store(record)
        XCTAssertEqual(NoteRecovery.load(id: record.id, vaultID: vault)?.id, record.id)
        let folder = recoveryBase.appendingPathComponent(vault.uuidString)
        let real = folder.appendingPathComponent("\(record.id.uuidString).jetrecovery")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: real, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.createSymbolicLink(at: real, withDestinationURL: copy)
        XCTAssertNil(NoteRecovery.load(id: record.id, vaultID: vault))
        XCTAssertTrue(NoteRecovery.records(vaultID: vault).isEmpty)
    }

    func testRecordsListsRegularRecordsAndSkipsADirectoryNamedLikeOne() throws {
        let vault = UUID()
        let record = RecoveryRecord(id: UUID(), vaultID: vault, relativePath: "A.md", base: .absent,
                                    content: Data("x".utf8), reason: "test")
        try NoteRecovery.store(record)
        let folder = recoveryBase.appendingPathComponent(vault.uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("\(UUID().uuidString).jetrecovery"),
                                                withIntermediateDirectories: false)
        XCTAssertEqual(NoteRecovery.records(vaultID: vault).map(\.id), [record.id])
    }

    @MainActor
    func testRecordsAreKeyedByVaultIDNotFolder() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            note.text = "Unsaved"
            readOnlyDirectory(root) { note.saveNow() }
            let sameFolderOtherVault = MarkdownNoteModel(url: url, location: loc(root, "Note.md", vault: UUID()))
            sameFolderOtherVault.checkForRecovery()
            XCTAssertNil(sameFolderOtherVault.recoveryOffer)
            XCTAssertEqual(NoteRecovery.records(vaultID: testVault).count, 1)
            NoteRecovery.removeVault(testVault)
            XCTAssertFalse(FileManager.default.fileExists(atPath: recoveryBase.appendingPathComponent(testVault.uuidString).path))
        }
    }

    @MainActor
    func testRecordIsOfferedAfterTheVaultFolderMoves() throws {
        try withDirectory { first in
            try withDirectory { second in
                try Data("Before".utf8).write(to: first.appendingPathComponent("Note.md"))
                try Data("Before".utf8).write(to: second.appendingPathComponent("Note.md"))
                let note = MarkdownNoteModel(url: first.appendingPathComponent("Note.md"), location: loc(first, "Note.md"))
                note.text = "Unsaved"
                readOnlyDirectory(first) { note.saveNow() }
                let moved = MarkdownNoteModel(url: second.appendingPathComponent("Note.md"), location: loc(second, "Note.md"))
                moved.checkForRecovery()
                XCTAssertNotNil(moved.recoveryOffer)
            }
        }
    }

    func testOldFormatRecoveryFilesAreIgnored() throws {
        let hashDirectory = recoveryBase.appendingPathComponent(String(repeating: "ab", count: 16))
        try FileManager.default.createDirectory(at: hashDirectory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: hashDirectory.appendingPathComponent("a.recovery.json"))
        try Data("kept".utf8).write(to: hashDirectory.appendingPathComponent("a.md"))
        XCTAssertTrue(NoteRecovery.records(vaultID: testVault).isEmpty)
        let vaultFolder = recoveryBase.appendingPathComponent(testVault.uuidString)
        try FileManager.default.createDirectory(at: vaultFolder, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: vaultFolder.appendingPathComponent("\(UUID().uuidString).jetrecovery"))
        XCTAssertTrue(NoteRecovery.records(vaultID: testVault).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultFolder.path).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hashDirectory.appendingPathComponent("a.md").path))
    }

    // MARK: Commit and restore

    private func conflictCopies(_ root: URL, prefix: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix + " (conflict ") }
    }

    @MainActor
    func testRestoreAfterSyncKeepsNewerTextInConflictCopy() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("A".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            note.text = "Draft"
            readOnlyDirectory(root) { XCTAssertEqual(note.saveNow(), .protected) }
            try Data("B".utf8).write(to: url)
            let reopened = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            reopened.checkForRecovery()
            XCTAssertEqual(reopened.recoveryOfferCount, 1)
            reopened.restoreRecovery()
            XCTAssertEqual(try Data(contentsOf: url), Data("Draft".utf8))
            let copies = try conflictCopies(root, prefix: "Note")
            XCTAssertEqual(copies.count, 1)
            XCTAssertEqual(try Data(contentsOf: copies[0]), Data("B".utf8))
            XCTAssertEqual(recoveryFiles().count, 0)
            XCTAssertNil(reopened.problem)
        }
    }

    @MainActor
    func testRestoreAfterSyncKeepsNewerInkInConflictCopy() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            try InkDocument(paper: .grid).encoded().write(to: url)
            let note = InkNoteModel(url: url, location: loc(root, "Note.ink"))
            let text = try XCTUnwrap(note.addText("Draft", at: .zero))
            readOnlyDirectory(root) { XCTAssertEqual(note.saveNow(), .protected) }
            let theirs = InkDocument(paper: .lined).encoded()
            try theirs.write(to: url)
            let reopened = InkNoteModel(url: url, location: loc(root, "Note.ink"))
            reopened.checkForRecovery()
            reopened.restoreRecovery()
            XCTAssertEqual(InkDocument.decode(try Data(contentsOf: url))?.texts, [text])
            let copies = try conflictCopies(root, prefix: "Note")
            XCTAssertEqual(copies.count, 1)
            XCTAssertEqual(try Data(contentsOf: copies[0]), theirs)
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testRestoreRefusesNewerFormatInkAndKeepsTheRecord() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            let original = InkDocument(paper: .grid).encoded()
            try original.write(to: url)
            let location = loc(root, "Note.ink")
            let record = RecoveryRecord(id: UUID(), vaultID: location.vaultID, relativePath: "Note.ink",
                                        base: .of(original), content: try newerInk(), reason: "test")
            try NoteRecovery.store(record)
            let note = InkNoteModel(url: url, location: location)
            note.checkForRecovery()
            XCTAssertEqual(note.recoveryOfferCount, 1)
            note.restoreRecovery()
            XCTAssertEqual(note.recoveryOfferCount, 1)
            XCTAssertFalse(note.hasUnsavedChanges)
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertNotNil(NoteRecovery.load(id: record.id, vaultID: location.vaultID))
        }
    }

    @MainActor
    func testRestoreAfterExternalDeleteDoesNotRecreateNote() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("A".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            note.text = "Draft"
            readOnlyDirectory(root) { note.saveNow() }
            try FileManager.default.removeItem(at: url)
            let reopened = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            reopened.checkForRecovery()
            reopened.restoreRecovery()
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(recoveryFiles().count, 1)
            XCTAssertEqual(reopened.problem?.isGone, true)
            XCTAssertEqual(reopened.problem?.backedUp, true)
        }
    }

    @MainActor
    func testMCPMoveDuringEditKeepsNoteMovedUntilRecreated() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Original".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            note.text = "X"
            let result = VaultTools(root: root).call("move_note", ["path": "Note.md", "destination": "Moved.md"])
            XCTAssertFalse(result.isError)
            XCTAssertEqual(note.saveNow(), .protected)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Moved.md")), Data("Original".utf8))
            XCTAssertTrue(note.isGone)
            XCTAssertTrue(note.isEditable)
            XCTAssertTrue(NoteBanners<MarkdownNoteModel>.problemText(try XCTUnwrap(note.problem), hasUnsavedEdit: note.pendingEdit != nil)
                .contains("Your changes are kept."))
            XCTAssertEqual(recoveryFiles().count, 1)
            XCTAssertEqual(note.saveNow(allowCreate: true), .clean)
            XCTAssertEqual(try Data(contentsOf: url), Data("X".utf8))
            XCTAssertFalse(note.isGone)
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testInkEditabilityChangesWithoutANewGenerationAndRefreshesTheCanvas() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            let bytes = InkDocument(paper: .grid).encoded()
            try bytes.write(to: url)
            let note = InkNoteModel(url: url, location: loc(root, "Note.ink"))
            let generation = note.generation
            XCTAssertTrue(note.isEditable)
            XCTAssertTrue(InkNoteModel.canvasNeedsEditStateRefresh(appliedEditable: nil, editable: note.isEditable))
            XCTAssertFalse(InkNoteModel.canvasNeedsEditStateRefresh(appliedEditable: true, editable: note.isEditable))
            try FileManager.default.removeItem(at: url)
            note.reloadIfChangedOnDisk()
            XCTAssertFalse(note.isEditable)
            XCTAssertEqual(note.generation, generation)
            XCTAssertTrue(InkNoteModel.canvasNeedsEditStateRefresh(appliedEditable: true, editable: note.isEditable))
            // Identical contents returning make it editable again, still without a new drawing.
            try bytes.write(to: url)
            note.reloadIfChangedOnDisk()
            XCTAssertTrue(note.isEditable)
            XCTAssertEqual(note.generation, generation)
            XCTAssertTrue(InkNoteModel.canvasNeedsEditStateRefresh(appliedEditable: false, editable: note.isEditable))
        }
    }

    @MainActor
    func testLosingEditabilityClosesTheTextEditorAndRefusesFurtherDrafts() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            try InkDocument(paper: .grid).encoded().write(to: url)
            let note = InkNoteModel(url: url, location: loc(root, "Note.ink"))
            let draft = InkText(id: "t", text: "Typing", origin: .zero, width: 160)
            note.updateTextDraft(draft)
            XCTAssertEqual(note.textDraft, draft)
            XCTAssertEqual(note.saveNow(), .clean)
            XCTAssertFalse(InkNoteModel.canvasShouldCloseTextEditor(editable: note.isEditable, editorOpen: true))
            try FileManager.default.removeItem(at: url)
            note.reloadIfChangedOnDisk()
            XCTAssertFalse(note.isEditable)
            XCTAssertTrue(InkNoteModel.canvasShouldCloseTextEditor(editable: note.isEditable, editorOpen: true))
            XCTAssertFalse(InkNoteModel.canvasShouldCloseTextEditor(editable: note.isEditable, editorOpen: false))
            let before = note.textDraft
            note.updateTextDraft(InkText(id: "t", text: "More keystrokes", origin: .zero, width: 160))
            XCTAssertEqual(note.textDraft, before)
        }
    }

    @MainActor
    func testFoldingASavedDraftClosesTheCanvasEditorBeforeChangedBytesReturn() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            let moved = root.appendingPathComponent("Moved.ink")
            let boxA = InkText(id: "a", text: "A old", origin: .zero, width: 160)
            try InkDocument(paper: .grid, texts: [boxA]).encoded().write(to: url)
            let note = InkNoteModel(url: url, location: loc(root, "Note.ink"))
            var closes: [InkText?] = []
            note.textDraftReloaded = { closes.append($0) }
            var typed = boxA
            typed.text = "A new"
            note.updateTextDraft(typed)
            XCTAssertEqual(note.saveNow(), .clean)
            try FileManager.default.moveItem(at: url, to: moved)
            note.reloadIfChangedOnDisk()
            // The canvas is told to close its editor at once, before any refresh.
            XCTAssertEqual(closes.count, 1)
            XCTAssertNil(closes.first ?? InkText(id: "x", text: "", origin: .zero, width: 1))
            // Another device rewords box A while the file is away; it comes back changed.
            var remote = boxA
            remote.text = "A remote"
            try FileManager.default.removeItem(at: moved)
            try InkDocument(paper: .grid, texts: [remote]).encoded().write(to: url)
            note.reloadIfChangedOnDisk()
            XCTAssertTrue(note.isEditable)
            note.updateTextDraft(InkText(id: "b", text: "B new", origin: CGPoint(x: 0, y: 80), width: 160))
            XCTAssertEqual(note.saveNow(), .clean)
            let onDisk = try XCTUnwrap(InkDocument.decodeRecoveringElements(try Data(contentsOf: url)))
            XCTAssertEqual((onDisk.texts ?? []).first { $0.id == "a" }?.text, "A remote")
            XCTAssertEqual((onDisk.texts ?? []).first { $0.id == "b" }?.text, "B new")
        }
    }

    @MainActor
    func testSavedTextDraftSurvivesFileMovedAwayAndBackWithSameBytes() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.ink")
            let moved = root.appendingPathComponent("Moved.ink")
            let boxA = InkText(id: "a", text: "A old", origin: .zero, width: 160)
            try InkDocument(paper: .grid, texts: [boxA]).encoded().write(to: url)
            let note = InkNoteModel(url: url, location: loc(root, "Note.ink"))
            var typed = boxA
            typed.text = "A new"
            note.updateTextDraft(typed)
            XCTAssertEqual(note.saveNow(), .clean)
            let savedBytes = try Data(contentsOf: url)
            try FileManager.default.moveItem(at: url, to: moved)
            note.reloadIfChangedOnDisk()
            XCTAssertFalse(note.isEditable)
            note.updateTextDraft(nil)
            try FileManager.default.moveItem(at: moved, to: url)
            XCTAssertEqual(try Data(contentsOf: url), savedBytes)
            note.reloadIfChangedOnDisk()
            XCTAssertTrue(note.isEditable)
            note.updateTextDraft(InkText(id: "b", text: "B new", origin: CGPoint(x: 0, y: 80), width: 160))
            XCTAssertEqual(note.saveNow(), .clean)
            let onDisk = try XCTUnwrap(InkDocument.decodeRecoveringElements(try Data(contentsOf: url)))
            XCTAssertEqual((onDisk.texts ?? []).first { $0.id == "a" }?.text, "A new")
            XCTAssertEqual((onDisk.texts ?? []).first { $0.id == "b" }?.text, "B new")
        }
    }

    @MainActor
    func testCleanEditorWhoseNoteIsDeletedBecomesGoneAndRecovers() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("A".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            try FileManager.default.removeItem(at: url)
            note.reloadIfChangedOnDisk()
            XCTAssertTrue(note.isGone)
            XCTAssertFalse(note.isEditable)
            XCTAssertEqual(note.problem?.isGone, true)
            XCTAssertEqual(note.problem?.backedUp, false)
            XCTAssertFalse(note.hasUnsavedChanges)
            XCTAssertNil(note.pendingEdit)
            let text = NoteBanners<MarkdownNoteModel>.problemText(try XCTUnwrap(note.problem), hasUnsavedEdit: note.pendingEdit != nil)
            XCTAssertEqual(text, "This note was moved or deleted. No unsaved changes.")
            XCTAssertEqual(note.text, "A")
            note.text = "ignored"
            XCTAssertEqual(note.text, "A")
            XCTAssertEqual(note.saveNow(), .clean)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            try Data("New".utf8).write(to: url)
            note.reloadIfChangedOnDisk()
            XCTAssertFalse(note.isGone)
            XCTAssertTrue(note.isEditable)
            XCTAssertEqual(note.text, "New")
        }
    }

    @MainActor
    func testTwoRestoresGoThroughCommitInOrder() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("A".utf8).write(to: url)
            let first = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            let second = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            first.text = "one"
            second.text = "two"
            readOnlyDirectory(root) { first.saveNow(); second.saveNow() }
            XCTAssertEqual(recoveryFiles().count, 2)
            let reopened = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            reopened.checkForRecovery()
            XCTAssertEqual(reopened.recoveryOfferCount, 2)
            reopened.restoreRecovery()
            XCTAssertEqual(try Data(contentsOf: url), Data("two".utf8))
            XCTAssertEqual(reopened.recoveryOfferCount, 1)
            reopened.restoreRecovery()
            XCTAssertEqual(try Data(contentsOf: url), Data("one".utf8))
            let copies = try conflictCopies(root, prefix: "Note")
            XCTAssertEqual(copies.count, 1)
            XCTAssertEqual(try Data(contentsOf: copies[0]), Data("two".utf8))
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testClaimedRecordCannotBeRestoredElsewhere() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("A".utf8).write(to: url)
            let owner = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            owner.text = "Mine"
            readOnlyDirectory(root) { owner.saveNow() }
            let claimed = try XCTUnwrap(owner.recordID)
            let other = MarkdownNoteModel(url: url, location: loc(root, "Note.md"))
            other.checkForRecovery(excluding: [claimed])
            XCTAssertNil(other.recoveryOffer)
            other.checkForRecovery()
            XCTAssertNotNil(other.recoveryOffer)
            other.restoreRecovery(claimed: [claimed])
            XCTAssertEqual(try Data(contentsOf: url), Data("A".utf8))
            XCTAssertNil(other.recoveryOffer)
            XCTAssertEqual(recoveryFiles().count, 1)
        }
    }

    // MARK: Delete, rename and move with open editors

    @MainActor
    private func makeSession(_ root: URL) throws -> VaultSession {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        return VaultSession(ref: VaultRef(name: "Test", location: root.path))
    }

    @MainActor
    func testDeletingNoteWithPendingEditKeepsItDeleted() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: session.location(for: "Note.md"))
            let id = session.register(note)
            note.text = "Pending"
            session.delete("Note.md")
            note.saveNow()  // the editor closing
            session.unregisterEditor(id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(note.hasUnsavedChanges)

            // Also with a failing save in flight: nothing is left in recovery.
            try Data("Again".utf8).write(to: url)
            let other = MarkdownNoteModel(url: url, location: session.location(for: "Note.md"))
            _ = session.register(other)
            other.text = "Unsaved"
            readOnlyDirectory(root) { other.saveNow() }
            XCTAssertEqual(recoveryFiles().count, 1)
            session.delete("Note.md")
            XCTAssertEqual(recoveryFiles().count, 0)
            other.saveNow()
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @MainActor
    func testRenameIsRefusedWhenFlushFailsAndNothingIsLost() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url, location: session.location(for: "Note.md"))
            _ = session.register(note)
            note.text = "Pending"
            var refused = false
            readOnlyDirectory(root) {
                session.rename("Note.md", to: "Renamed")
                refused = session.fileOperationError != nil
            }
            XCTAssertTrue(refused)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Renamed.md").path))
            XCTAssertEqual(note.text, "Pending")
            XCTAssertTrue(note.hasUnsavedChanges)
            XCTAssertEqual(recoveryFiles().count, 1)
            // Once saving works the rename goes through with the edit saved first.
            session.fileOperationError = nil
            session.rename("Note.md", to: "Renamed")
            XCTAssertNil(session.fileOperationError)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Renamed.md")), Data("Pending".utf8))
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    // MARK: Editor lifecycle

    @MainActor
    private func openNote(_ session: VaultSession, _ root: URL, _ name: String, _ content: String = "Before") throws
        -> (model: MarkdownNoteModel, id: UUID) {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { try Data(content.utf8).write(to: url) }
        let model = MarkdownNoteModel(url: url, location: session.location(for: name))
        return (model, session.register(model))
    }

    @MainActor
    func testFailedDeleteKeepsOpenEditorAndItsEdit() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (note, _) = try openNote(session, root, "Note.md")
            note.text = "P"
            readOnlyDirectory(root) { session.delete("Note.md") }
            XCTAssertNotNil(session.fileOperationError)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Note.md").path))
            XCTAssertEqual(note.text, "P")
            XCTAssertTrue(note.hasUnsavedChanges)
            XCTAssertEqual(note.saveNow(), .clean)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Note.md")), Data("P".utf8))
        }
    }

    @MainActor
    func testDeleteTreatsAnUninspectablePathAsNotRemoved() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (note, _) = try openNote(session, root, "Sub/Note.md")
            note.text = "P"
            let folder = root.appendingPathComponent("Sub")
            chmod(folder.path, 0o600)
            defer { chmod(folder.path, 0o755) }
            XCTAssertEqual(note.saveNow(), .protected)
            XCTAssertEqual(recoveryFiles().count, 1)
            session.delete("Sub/Note.md")
            XCTAssertNotNil(session.fileOperationError)
            XCTAssertEqual(recoveryFiles().count, 1)
            XCTAssertEqual(note.text, "P")
            XCTAssertTrue(note.hasUnsavedChanges)
            chmod(folder.path, 0o755)
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Note.md").path))
            XCTAssertEqual(note.saveNow(), .clean)
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Note.md")), Data("P".utf8))
        }
    }

    @MainActor
    func testFailedDeleteKeepsTheRecordOfAFailedSave() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (note, _) = try openNote(session, root, "Note.md")
            note.text = "P"
            readOnlyDirectory(root) {
                XCTAssertEqual(note.saveNow(), .protected)
                session.delete("Note.md")
            }
            XCTAssertNotNil(session.fileOperationError)
            XCTAssertEqual(recoveryFiles().count, 1)
            XCTAssertTrue(note.hasUnsavedChanges)
        }
    }

    @MainActor
    func testSuccessfulDeleteDetachesEditorAndDropsRecord() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (note, _) = try openNote(session, root, "Note.md")
            note.text = "P"
            readOnlyDirectory(root) { XCTAssertEqual(note.saveNow(), .protected) }
            XCTAssertEqual(recoveryFiles().count, 1)
            session.delete("Note.md")
            XCTAssertNil(session.fileOperationError)
            XCTAssertEqual(recoveryFiles().count, 0)
            XCTAssertFalse(note.hasUnsavedChanges)
            XCTAssertEqual(note.saveNow(), .clean)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Note.md").path))
        }
    }

    @MainActor
    func testPartialFolderDeleteOnlyClearsWhatWasRemoved() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (a, _) = try openNote(session, root, "F/A.md")
            let (b, _) = try openNote(session, root, "F/B.md")
            a.text = "edit A"
            b.text = "edit B"
            readOnlyDirectory(root.appendingPathComponent("F")) {
                a.saveNow()
                b.saveNow()
            }
            XCTAssertEqual(recoveryFiles().count, 2)
            let saved = VaultSession.removeItem
            VaultSession.removeItem = { url in
                try FileManager.default.removeItem(at: url.appendingPathComponent("A.md"))
                throw CocoaError(.fileWriteUnknown)
            }
            defer { VaultSession.removeItem = saved }
            session.delete("F")
            XCTAssertNotNil(session.fileOperationError)
            XCTAssertFalse(a.hasUnsavedChanges)
            XCTAssertTrue(b.hasUnsavedChanges)
            XCTAssertEqual(NoteRecovery.records(vaultID: session.ref.id).map(\.relativePath), ["F/B.md"])
            XCTAssertEqual(a.saveNow(), .clean)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("F/A.md").path))
            XCTAssertEqual(b.saveNow(), .clean)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("F/B.md")), Data("edit B".utf8))
        }
    }

    @MainActor
    func testEditWithNoRecordIsUnprotectedUntilItCanBeStored() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (note, _) = try openNote(session, root, "Note.md")
            note.text = "Edit"
            try FileManager.default.createDirectory(at: recoveryBase, withIntermediateDirectories: true)
            chmod(recoveryBase.path, 0o500)
            defer { chmod(recoveryBase.path, 0o700) }
            try readOnlyDirectory(root) {
                XCTAssertEqual(note.saveNow(), .unprotected)
                XCTAssertEqual(note.problem?.backedUp, false)
                XCTAssertEqual(note.text, "Edit")
                XCTAssertTrue(note.hasUnsavedChanges)
                session.rename("Note.md", to: "Renamed")
                XCTAssertNotNil(session.fileOperationError)
                XCTAssertEqual(session.protectEdits(), ["Note.md"])
                XCTAssertEqual(recoveryFiles().count, 0)
                chmod(recoveryBase.path, 0o700)
                XCTAssertEqual(session.flushEditors(), .protected)
                XCTAssertEqual(recoveryFiles().count, 1)
                XCTAssertTrue(session.protectEdits().isEmpty)
            }
        }
    }

    @MainActor
    func testClosingAWindowWithAnUnprotectedEditKeepsItForTheNextOne() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (note, id) = try openNote(session, root, "Note.md")
            note.text = "Edit"
            try FileManager.default.createDirectory(at: recoveryBase, withIntermediateDirectories: true)
            chmod(recoveryBase.path, 0o500)
            defer { chmod(recoveryBase.path, 0o700) }
            readOnlyDirectory(root) { session.editorClosed(id) }
            XCTAssertEqual(session.unprotectedEdits.count, 1)
            XCTAssertEqual(session.flushEditors(), .unprotected)

            let next = MarkdownNoteModel(url: root.appendingPathComponent("Note.md"), location: session.location(for: "Note.md"))
            _ = session.editorAppeared(next)
            XCTAssertEqual(next.text, "Edit")
            XCTAssertTrue(next.hasUnsavedChanges)
            XCTAssertTrue(session.unprotectedEdits.isEmpty)
            XCTAssertEqual(next.saveNow(), .clean)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Note.md")), Data("Edit".utf8))
        }
    }

    @MainActor
    func testRefusedAdoptionKeepsTheUnprotectedEditParked() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (note, id) = try openNote(session, root, "Note.md")
            note.text = "Edit"
            try FileManager.default.createDirectory(at: recoveryBase, withIntermediateDirectories: true)
            chmod(recoveryBase.path, 0o500)
            defer { chmod(recoveryBase.path, 0o700) }
            readOnlyDirectory(root) { session.editorClosed(id) }
            XCTAssertEqual(session.unprotectedEdits.count, 1)

            let file = root.appendingPathComponent("Note.md")
            chmod(file.path, 0o000)
            defer { chmod(file.path, 0o644) }
            let refused = MarkdownNoteModel(url: file, location: session.location(for: "Note.md"))
            XCTAssertTrue(refused.isReadOnly)
            _ = session.editorAppeared(refused)
            XCTAssertEqual(session.unprotectedEdits.count, 1)
            XCTAssertEqual(session.protectEdits(), ["Note.md"])

            chmod(file.path, 0o644)
            let next = MarkdownNoteModel(url: file, location: session.location(for: "Note.md"))
            _ = session.editorAppeared(next)
            XCTAssertEqual(next.text, "Edit")
            XCTAssertTrue(session.unprotectedEdits.isEmpty)
        }
    }

    @MainActor
    func testTwoWindowsKeepSeparateRecordsAndClaimThem() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (first, _) = try openNote(session, root, "Note.md", "A")
            let (second, secondID) = try openNote(session, root, "Note.md", "A")
            first.text = "one"
            second.text = "two"
            readOnlyDirectory(root) { first.saveNow(); second.saveNow() }
            XCTAssertEqual(recoveryFiles().count, 2)
            XCTAssertNotEqual(first.recordID, second.recordID)
            let secondRecord = try XCTUnwrap(second.recordID)
            XCTAssertEqual(first.saveNow(), .clean)
            XCTAssertEqual(NoteRecovery.records(vaultID: session.ref.id).map(\.id), [secondRecord])

            let third = MarkdownNoteModel(url: root.appendingPathComponent("Note.md"), location: session.location(for: "Note.md"))
            _ = session.editorAppeared(third)
            XCTAssertNil(third.recoveryOffer)
            session.unregisterEditor(secondID)
            third.checkForRecovery(excluding: session.claimedRecordIDs)
            XCTAssertEqual(third.recoveryOffer?.id, secondRecord)
        }
    }

    @MainActor
    func testStaleOfferInASecondWindowCannotDiscardAClaimedRecord() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            var failed: MarkdownNoteModel? = MarkdownNoteModel(url: url, location: session.location(for: "Note.md"))
            failed?.text = "Draft"
            readOnlyDirectory(root) { failed?.saveNow() }
            failed = nil
            let (first, _) = try openNote(session, root, "Note.md")
            let (second, _) = try openNote(session, root, "Note.md")
            first.checkForRecovery(excluding: session.claimedRecordIDs)
            second.checkForRecovery(excluding: session.claimedRecordIDs)
            let offered = try XCTUnwrap(first.recoveryOffer?.id)
            XCTAssertEqual(second.recoveryOffer?.id, offered)

            readOnlyDirectory(root) { first.restoreRecovery(claimed: session.claimedRecordIDs) }
            XCTAssertEqual(first.text, "Draft")
            XCTAssertEqual(first.recordID, offered)
            second.discardRecovery(claimed: session.claimedRecordIDs)
            XCTAssertNil(second.recoveryOffer)
            XCTAssertEqual(NoteRecovery.records(vaultID: session.ref.id).map(\.id), [offered])
            XCTAssertEqual(first.saveNow(), .clean)
            XCTAssertEqual(try Data(contentsOf: url), Data("Draft".utf8))
        }
    }

    @MainActor
    func testRenameCarriesAnUnclaimedRecordAlong() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            var note: MarkdownNoteModel? = MarkdownNoteModel(url: url, location: session.location(for: "Note.md"))
            note?.text = "Draft"
            readOnlyDirectory(root) { note?.saveNow() }
            note = nil
            session.rename("Note.md", to: "Renamed")
            XCTAssertNil(session.fileOperationError)
            XCTAssertEqual(NoteRecovery.records(vaultID: session.ref.id).map(\.relativePath), ["Renamed.md"])
            let renamed = root.appendingPathComponent("Renamed.md")
            let reopened = MarkdownNoteModel(url: renamed, location: session.location(for: "Renamed.md"))
            _ = session.editorAppeared(reopened)
            XCTAssertNotNil(reopened.recoveryOffer)
            reopened.restoreRecovery(claimed: session.claimedRecordIDs)
            XCTAssertEqual(try Data(contentsOf: renamed), Data("Draft".utf8))
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testStrandedRecordRestoresAsNewNoteWithoutOverwriting() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let record = RecoveryRecord(id: UUID(), vaultID: session.ref.id, relativePath: "Folder/Gone.md",
                                        base: .of(Data("x".utf8)), content: Data("Kept".utf8), reason: "test")
            try NoteRecovery.store(record)
            session.refreshStrandedRecords()
            XCTAssertEqual(session.strandedRecords.count, 1)
            XCTAssertTrue(session.asksAboutStrandedRecords)
            session.restoreStrandedRecords()
            let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Folder").path)
            XCTAssertEqual(names.count, 1)
            XCTAssertTrue(names[0].hasPrefix("Gone (recovered "))
            XCTAssertTrue(names[0].hasSuffix(").md"))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Folder/" + names[0])), Data("Kept".utf8))
            XCTAssertTrue(session.strandedRecords.isEmpty)
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testStrandedAnnotationRecordRestoresAsVisibleInkFile() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Docs"), withIntermediateDirectories: true)
            let pdf = root.appendingPathComponent("Docs/Report.pdf")
            let sidecar = root.appendingPathComponent("Docs/.Report.pdf.ink")
            try Data("%PDF".utf8).write(to: pdf)
            try InkDocument().encoded().write(to: sidecar)
            let note = InkNoteModel(url: sidecar, location: session.location(for: "Docs/.Report.pdf.ink"))
            XCTAssertNotNil(note.addText("Margin note", at: .zero))
            readOnlyDirectory(root.appendingPathComponent("Docs")) { note.saveNow() }
            XCTAssertEqual(recoveryFiles().count, 1)
            try FileManager.default.removeItem(at: pdf)
            try FileManager.default.removeItem(at: sidecar)
            note.detach()

            session.refreshStrandedRecords()
            XCTAssertEqual(session.strandedRecords.count, 1)
            session.restoreStrandedRecords()
            XCTAssertNil(session.fileOperationError)
            let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Docs").path)
            XCTAssertEqual(names.count, 1)
            XCTAssertTrue(names[0].hasPrefix("Report (recovered annotations "), names[0])
            XCTAssertTrue(names[0].hasSuffix(").ink"))
            let restored = try Data(contentsOf: root.appendingPathComponent("Docs/" + names[0]))
            XCTAssertEqual(InkDocument.decode(restored)?.texts?.map(\.text), ["Margin note"])
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testFailedFirstAnnotationSaveIsStrandedOnceThePDFIsGone() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Docs"), withIntermediateDirectories: true)
            let pdf = root.appendingPathComponent("Docs/Report.pdf")
            try Data("%PDF".utf8).write(to: pdf)
            let note = InkNoteModel(url: root.appendingPathComponent("Docs/.Report.pdf.ink"),
                                    location: session.location(for: "Docs/.Report.pdf.ink"))
            XCTAssertNotNil(note.addText("First margin", at: .zero))
            readOnlyDirectory(root.appendingPathComponent("Docs")) { note.saveNow() }
            let records = NoteRecovery.records(vaultID: session.ref.id)
            XCTAssertEqual(records.map(\.base), [.absent])
            note.detach()

            session.refreshStrandedRecords()
            XCTAssertTrue(session.strandedRecords.isEmpty)
            try FileManager.default.removeItem(at: pdf)
            session.refreshStrandedRecords()
            XCTAssertEqual(session.strandedRecords.map(\.id), records.map(\.id))
            session.restoreStrandedRecords()
            let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Docs").path)
            XCTAssertEqual(names.count, 1)
            XCTAssertTrue(names[0].hasPrefix("Report (recovered annotations "), names[0])
            let restored = try Data(contentsOf: root.appendingPathComponent("Docs/" + names[0]))
            XCTAssertEqual(InkDocument.decode(restored)?.texts?.map(\.text), ["First margin"])
            XCTAssertEqual(recoveryFiles().count, 0)
        }
    }

    @MainActor
    func testSidecarLeftBehindByAnExternalMoveIsStranded() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let pdf = root.appendingPathComponent("Report.pdf")
            let sidecar = root.appendingPathComponent(".Report.pdf.ink")
            try Data("%PDF".utf8).write(to: pdf)
            try InkDocument().encoded().write(to: sidecar)
            let note = InkNoteModel(url: sidecar, location: session.location(for: "\(".Report.pdf.ink")"))
            XCTAssertNotNil(note.addText("Kept", at: .zero))
            readOnlyDirectory(root) { note.saveNow() }
            note.detach()
            session.refreshStrandedRecords()
            XCTAssertTrue(session.strandedRecords.isEmpty)
            // The PDF is moved away outside Jet; its hidden sidecar stays where it was.
            try FileManager.default.moveItem(at: pdf, to: root.appendingPathComponent("Moved.pdf"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
            session.refreshStrandedRecords()
            XCTAssertEqual(session.strandedRecords.map(\.relativePath), [".Report.pdf.ink"])
        }
    }

    @MainActor
    func testFailedPDFDeleteKeepsItsAnnotations() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let pdf = root.appendingPathComponent("Report.pdf")
            let sidecar = root.appendingPathComponent(".Report.pdf.ink")
            try Data("%PDF".utf8).write(to: pdf)
            try InkDocument().encoded().write(to: sidecar)
            let saved = VaultSession.removeItem
            VaultSession.removeItem = { url in
                if url.lastPathComponent == "Report.pdf" { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
            defer { VaultSession.removeItem = saved }
            session.delete("Report.pdf")
            XCTAssertNotNil(session.fileOperationError)
            XCTAssertTrue(FileManager.default.fileExists(atPath: pdf.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
            // When the PDF does go, its annotations go with it.
            VaultSession.removeItem = saved
            session.delete("Report.pdf")
            XCTAssertFalse(FileManager.default.fileExists(atPath: pdf.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        }
    }

    // MARK: Close, forget and quit

    @MainActor
    private func unprotectedNote(_ session: VaultSession, _ root: URL, _ body: (MarkdownNoteModel) throws -> Void) throws {
        let (note, _) = try openNote(session, root, "Note.md")
        note.text = "Edit"
        try FileManager.default.createDirectory(at: recoveryBase, withIntermediateDirectories: true)
        let folders: [URL] = [recoveryBase!] + ((try? FileManager.default.contentsOfDirectory(
            at: recoveryBase, includingPropertiesForKeys: nil)) ?? [])
        for folder in folders { chmod(folder.path, 0o500) }
        defer { for folder in folders { chmod(folder.path, 0o700) } }
        try readOnlyDirectory(root) {
            XCTAssertEqual(note.saveNow(), .unprotected)
            try body(note)
        }
    }

    @MainActor
    func testClosingAndForgettingAVaultAreRefusedWhileAnEditIsUnprotected() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let app = AppModel()
            let savedVaults = app.vaults
            app.vaults.append(session.ref)
            app.session = session
            defer { app.vaults = savedVaults }
            let kept = RecoveryRecord(id: UUID(), vaultID: session.ref.id, relativePath: "Other.md", base: .absent,
                                      content: Data("kept".utf8), reason: "test")
            try NoteRecovery.store(kept)
            let vaultFolder = recoveryBase.appendingPathComponent(session.ref.id.uuidString)
            try unprotectedNote(session, root) { note in
                XCTAssertFalse(app.closeVault())
                XCTAssertNotNil(session.fileOperationError)
                XCTAssertNotNil(app.session)
                app.forget(session.ref, deleteFiles: false)
                XCTAssertTrue(app.vaults.contains(session.ref))
                XCTAssertNotNil(app.session)
                note.discardChanges()
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFolder.path))
            app.forget(session.ref, deleteFiles: false)
            XCTAssertNil(app.session)
            XCTAssertFalse(app.vaults.contains(session.ref))
            XCTAssertFalse(FileManager.default.fileExists(atPath: vaultFolder.path))
        }
    }

    @MainActor
    func testRefusedVaultSwitchStopsFinderAndLinkOpens() throws {
        try withDirectory { rootA in
            try withDirectory { rootB in
                let sessionA = try makeSession(rootA)
                let sessionB = try makeSession(rootB)
                for root in [rootA, rootB] {
                    try FileManager.default.createDirectory(at: root.appendingPathComponent("Daily"), withIntermediateDirectories: true)
                    try Data("x".utf8).write(to: root.appendingPathComponent("Daily/Today.md"))
                }
                let app = AppModel()
                let savedVaults = app.vaults
                app.vaults = [sessionA.ref, sessionB.ref]
                app.session = sessionA
                defer { app.vaults = savedVaults }
                sessionA.selection = "Note.md"
                try unprotectedNote(sessionA, rootA) { note in
                    app.receive([rootB.appendingPathComponent("Daily/Today.md")])
                    XCTAssertTrue(app.session === sessionA)
                    XCTAssertEqual(sessionA.selection, "Note.md")
                    app.openFromLink(vault: sessionB.ref.id, path: "Daily/Today.md")
                    XCTAssertTrue(app.session === sessionA)
                    XCTAssertEqual(sessionA.selection, "Note.md")
                    XCTAssertFalse(app.open(sessionB.ref))
                    XCTAssertTrue(app.open(sessionA.ref))
                    XCTAssertTrue(app.session === sessionA)
                    XCTAssertEqual(sessionA.protectEdits(), ["Note.md"])
                    note.discardChanges()
                }
                XCTAssertTrue(app.open(sessionB.ref))
                XCTAssertTrue(app.session !== sessionA)
            }
        }
    }

    @MainActor
    func testQuitCheckListsUnprotectedNotesUntilDiscarded() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let app = AppModel()
            app.session = session
            AppLifecycle.shared.connect(app)
            defer { AppLifecycle.shared.protectEdits = { [] } }
            XCTAssertTrue(AppLifecycle.shared.protectEdits().isEmpty)
            try unprotectedNote(session, root) { note in
                XCTAssertEqual(AppLifecycle.shared.protectEdits(), ["Note.md"])
                note.discardChanges()
                XCTAssertTrue(AppLifecycle.shared.protectEdits().isEmpty)
            }
        }
    }

    @MainActor
    func testCaseOnlyRenameStillOffersTheRecordAndIsNotStranded() throws {
        try withDirectory { root in
            let values = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            try XCTSkipIf(values.volumeSupportsCaseSensitiveNames != false, "volume is case-sensitive")
            let session = try makeSession(root)
            let old = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: old)
            let editor = MarkdownNoteModel(url: old, location: session.location(for: "Note.md"))
            editor.text = "Draft"
            readOnlyDirectory(root) { editor.saveNow() }
            XCTAssertEqual(recoveryFiles().count, 1)

            let renamed = root.appendingPathComponent("note.md")
            try FileManager.default.moveItem(at: old, to: renamed)
            session.refreshStrandedRecords()
            XCTAssertTrue(session.strandedRecords.isEmpty)
            let reopened = MarkdownNoteModel(url: renamed, location: session.location(for: "note.md"))
            reopened.checkForRecovery()
            XCTAssertEqual(reopened.recoveryOffer?.id, editor.recordID)
        }
    }

    @MainActor
    func testPartialDeleteKeepsRecordOfChildThatWasUninspectableBefore() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let sub = root.appendingPathComponent("F/Sub")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let record = RecoveryRecord(id: UUID(), vaultID: session.ref.id, relativePath: "F/Sub/Gone.md", base: .absent,
                                        content: Data("edit".utf8), reason: "test")
            try NoteRecovery.store(record)
            chmod(sub.path, 0o000)
            defer { chmod(sub.path, 0o755) }
            let saved = VaultSession.removeItem
            VaultSession.removeItem = { _ in
                chmod(sub.path, 0o755)
                throw CocoaError(.fileWriteUnknown)
            }
            defer { VaultSession.removeItem = saved }
            session.delete("F")
            XCTAssertNotNil(session.fileOperationError)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("F").path))
            XCTAssertEqual(NoteRecovery.records(vaultID: session.ref.id).map(\.id), [record.id])
        }
    }

    @MainActor
    func testHardLinkedCaseVariantIsNotTheSameNoteOnCaseSensitiveVolume() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let first = root.appendingPathComponent("Note.md")
            try Data("x".utf8).write(to: first)
            let second = root.appendingPathComponent("note.md")
            if !FileManager.default.fileExists(atPath: second.path) {
                XCTAssertEqual(link(first.path, second.path), 0)
            }
            let storage = NoteStorage(url: second, location: session.location(for: "note.md"))
            XCTAssertFalse(storage.isThisNote("Note.md", caseInsensitiveVolume: { _ in false }))
            XCTAssertTrue(storage.isThisNote("Note.md", caseInsensitiveVolume: { _ in true }))
            XCTAssertTrue(storage.isThisNote("note.md", caseInsensitiveVolume: { _ in false }))
            XCTAssertFalse(storage.isThisNote("Other.md", caseInsensitiveVolume: { _ in true }))
        }
    }

    @MainActor
    func testCaseMatchAsksTheNoteFilesOwnVolumeNotTheVaultRoot() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let first = root.appendingPathComponent("Note.md")
            try Data("x".utf8).write(to: first)
            let second = root.appendingPathComponent("note.md")
            if !FileManager.default.fileExists(atPath: second.path) {
                XCTAssertEqual(link(first.path, second.path), 0)
            }
            let storage = NoteStorage(url: second, location: session.location(for: "note.md"))
            var asked: [String] = []
            // The vault root is case-insensitive but the note's own volume (mounted beneath) is not.
            XCTAssertFalse(storage.isThisNote("Note.md", caseInsensitiveVolume: { url in
                asked.append(url.lastPathComponent)
                return url.standardizedFileURL == root.standardizedFileURL
            }))
            XCTAssertTrue(asked.contains("note.md"))
            // Either file on a case-sensitive or unknown volume keeps exact matching.
            XCTAssertFalse(storage.isThisNote("Note.md", caseInsensitiveVolume: { $0.lastPathComponent == "Note.md" }))
            XCTAssertFalse(storage.isThisNote("Note.md", caseInsensitiveVolume: { $0.lastPathComponent == "note.md" }))
            XCTAssertTrue(storage.isThisNote("Note.md", caseInsensitiveVolume: { _ in true }))
        }
    }

    @MainActor
    func testOfferDisappearsFromOtherWindowOnceClaimed() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (other, _) = try openNote(session, root, "Note.md")
            let record = RecoveryRecord(id: UUID(), vaultID: session.ref.id, relativePath: "Note.md", base: .of(Data("Before".utf8)),
                                        content: Data("edit".utf8), reason: "test")
            try NoteRecovery.store(record)
            other.checkForRecovery()
            XCTAssertEqual(session.visibleOffers(for: other).map(\.id), [record.id])

            let (claimer, _) = try openNote(session, root, "Note.md")
            claimer.checkForRecovery()
            var changed = false
            withObservationTracking { _ = session.visibleOffers(for: other) } onChange: { changed = true }
            XCTAssertFalse(changed)
            readOnlyDirectory(root) { claimer.restoreRecovery() }
            XCTAssertEqual(claimer.recordID, record.id)
            XCTAssertTrue(changed)
            XCTAssertTrue(session.visibleOffers(for: other).isEmpty)
        }
    }

    @MainActor
    func testBannerActsOnTheDisplayedOfferWhenAnEarlierOneIsClaimed() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (viewer, _) = try openNote(session, root, "Note.md")
            let vaultID = session.ref.id
            func store(_ text: String, _ age: TimeInterval) throws -> UUID {
                let record = RecoveryRecord(id: UUID(), vaultID: vaultID, relativePath: "Note.md", base: .of(Data("Before".utf8)),
                                            content: Data(text.utf8), reason: "test",
                                            created: Date(timeIntervalSinceNow: -age), updated: Date(timeIntervalSinceNow: -age))
                try NoteRecovery.store(record)
                return record.id
            }
            let a = try store("A", 1), b = try store("B", 100)
            viewer.checkForRecovery()
            XCTAssertEqual(viewer.recoveryOffers.map(\.id), [a, b])
            // Another window claims A; the banner now shows B.
            let (holder, _) = try openNote(session, root, "Note.md")
            holder.adopt(PendingEdit(content: Data("A".utf8), base: .of(Data("Before".utf8)), recordID: a,
                                     relativePath: "Note.md", created: Date()))
            let shown = try XCTUnwrap(session.visibleOffers(for: viewer).first?.id)
            XCTAssertEqual(shown, b)

            // Through the banner's own button action, with the list the banner renders.
            RecoveryOfferActions.perform(.discard, on: session.visibleOffers(for: viewer), editor: viewer,
                                         claimed: session.claimedRecordIDs)
            XCTAssertNotNil(NoteRecovery.load(id: a, vaultID: session.ref.id))
            XCTAssertNil(NoteRecovery.load(id: b, vaultID: session.ref.id))

            let c = try store("C", 200)
            viewer.checkForRecovery()
            XCTAssertEqual(session.visibleOffers(for: viewer).first?.id, c)
            readOnlyDirectory(root) {
                RecoveryOfferActions.perform(.restore, on: session.visibleOffers(for: viewer), editor: viewer,
                                             claimed: session.claimedRecordIDs)
            }
            XCTAssertEqual(viewer.recordID, c)
            XCTAssertNotNil(NoteRecovery.load(id: a, vaultID: session.ref.id))
            XCTAssertEqual(holder.recordID, a)
        }
    }

    @MainActor
    func testDirectoryInPlaceOfARecordIsNeitherOfferedNorDeleted() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (viewer, _) = try openNote(session, root, "Note.md")
            let record = RecoveryRecord(id: UUID(), vaultID: session.ref.id, relativePath: "Note.md", base: .of(Data("Before".utf8)),
                                        content: Data("edit".utf8), reason: "test")
            try NoteRecovery.store(record)
            viewer.checkForRecovery()
            XCTAssertEqual(session.visibleOffers(for: viewer).map(\.id), [record.id])
            // Something replaces the record file with a directory after the offer was cached.
            let path = recoveryBase.appendingPathComponent(session.ref.id.uuidString)
                .appendingPathComponent("\(record.id.uuidString).jetrecovery")
            try FileManager.default.removeItem(at: path)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            let inside = path.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: inside)
            XCTAssertTrue(session.visibleOffers(for: viewer).isEmpty)
            NoteRecovery.remove(id: record.id, vaultID: session.ref.id)
            XCTAssertTrue(FileManager.default.fileExists(atPath: inside.path))
        }
    }

    func testSymlinkNamedLikeARecordIsNotRead() throws {
        let vaultID = UUID()
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("elsewhere-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        // A real record stored for another vault, then linked into this vault's folder under a record name.
        let other = RecoveryRecord(id: UUID(), vaultID: vaultID, relativePath: "Note.md", base: .absent,
                                   content: Data("x".utf8), reason: "test")
        try NoteRecovery.store(other)
        let folder = recoveryBase.appendingPathComponent(vaultID.uuidString)
        let real = folder.appendingPathComponent("\(other.id.uuidString).jetrecovery")
        let moved = elsewhere.appendingPathComponent("real.jetrecovery")
        try FileManager.default.moveItem(at: real, to: moved)
        try FileManager.default.createSymbolicLink(at: real, withDestinationURL: moved)
        XCTAssertTrue(NoteRecovery.records(vaultID: vaultID).isEmpty)
    }

    @MainActor
    func testConsumedRecordDisappearsFromOtherWindowsOffers() throws {
        try withDirectory { root in
            let session = try makeSession(root)
            let (first, _) = try openNote(session, root, "Note.md")
            let (second, _) = try openNote(session, root, "Note.md")
            let record = RecoveryRecord(id: UUID(), vaultID: session.ref.id, relativePath: "Note.md", base: .of(Data("Before".utf8)),
                                        content: Data("edit".utf8), reason: "test")
            try NoteRecovery.store(record)
            first.checkForRecovery()
            second.checkForRecovery()
            XCTAssertEqual(session.visibleOffers(for: second).map(\.id), [record.id])
            first.restoreRecovery(offer: record.id, claimed: session.claimedRecordIDs)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Note.md"), encoding: .utf8), "edit")
            XCTAssertNil(first.recordID)
            XCTAssertTrue(session.visibleOffers(for: second).isEmpty)

            let other = RecoveryRecord(id: UUID(), vaultID: session.ref.id, relativePath: "Note.md", base: .of(Data("edit".utf8)),
                                       content: Data("more".utf8), reason: "test")
            try NoteRecovery.store(other)
            first.checkForRecovery()
            second.checkForRecovery()
            var changed = false
            withObservationTracking { _ = session.visibleOffers(for: second) } onChange: { changed = true }
            first.discardRecovery(offer: other.id, claimed: session.claimedRecordIDs)
            XCTAssertTrue(changed)
            XCTAssertTrue(session.visibleOffers(for: second).isEmpty)
        }
    }

    // MARK: Save a Copy

    @MainActor
    func testDiscardAfterSaveACopyKeepsEditsMadeSinceTheSnapshot() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Note.md")
            try Data("Before".utf8).write(to: url)
            let note = MarkdownNoteModel(url: url)
            note.text = "Copied"
            let exported = try XCTUnwrap(note.copyData)
            note.text = "Copied and more"
            XCTAssertFalse(note.discardChanges(ifStill: exported))
            XCTAssertEqual(note.text, "Copied and more")
            XCTAssertTrue(note.hasUnsavedChanges)
            note.text = "Copied"
            XCTAssertTrue(note.discardChanges(ifStill: exported))
            XCTAssertEqual(note.text, "Before")
            XCTAssertFalse(note.hasUnsavedChanges)
        }
    }

    @MainActor
    func testInkDiscardAfterSaveACopyChecksTheSnapshot() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("Page.ink")
            try InkDocument().encoded().write(to: url)
            let note = InkNoteModel(url: url)
            let text = try XCTUnwrap(note.addText("One", at: .zero))
            let exported = try XCTUnwrap(note.copyData)
            note.updateText(text.id, to: "Two")
            XCTAssertFalse(note.discardChanges(ifStill: exported))
            XCTAssertEqual(note.texts.map(\.text), ["Two"])
            let again = try XCTUnwrap(note.copyData)
            XCTAssertTrue(note.discardChanges(ifStill: again))
            XCTAssertTrue(note.texts.isEmpty)
        }
    }

    // MARK: Annotation export

    func testAnnotationExportRefusesNewerVersionInsteadOfEmptyPage() throws {
        let text = InkText(id: "t", text: "Kept", origin: .zero, width: 160)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: InkDocument(texts: [text]).encoded()) as? [String: Any])
        json["version"] = 99
        let newer = try JSONSerialization.data(withJSONObject: json)
        guard case .newerVersion = AnnotationExport.evaluate(newer) else { return XCTFail("expected newerVersion") }
        guard case .document = AnnotationExport.evaluate(Data()) else { return XCTFail("empty file has no annotations") }
        guard case .document = AnnotationExport.evaluate(InkDocument(texts: [text]).encoded()) else { return XCTFail("current file exports") }
        guard case .unreadable = AnnotationExport.evaluate(Data("{".utf8)) else { return XCTFail("damaged file is not exported") }
        XCTAssertTrue(AnnotationExport.newerVersionMessage.contains("newer version of Jet"))
    }

    func testAnnotationExportFileReadFailuresAreNotEmptyAnnotations() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dir.appendingPathComponent("locked.ink").path)
            try? FileManager.default.removeItem(at: dir)
        }
        guard case .document = AnnotationExport.evaluate(contentsOf: dir.appendingPathComponent("missing.ink")) else {
            return XCTFail("a missing sidecar means no annotations")
        }
        let text = InkText(id: "t", text: "Kept", origin: .zero, width: 160)
        let valid = dir.appendingPathComponent("valid.ink")
        try InkDocument(texts: [text]).encoded().write(to: valid)
        guard case .document = AnnotationExport.evaluate(contentsOf: valid) else { return XCTFail("valid sidecar exports") }

        let locked = dir.appendingPathComponent("locked.ink")
        try InkDocument(texts: [text]).encoded().write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        if (try? Data(contentsOf: locked)) == nil {
            guard case .unreadable = AnnotationExport.evaluate(contentsOf: locked) else { return XCTFail("unreadable sidecar is refused") }
        }

        var corrupt = InkDocument(texts: [text])
        corrupt.drawing = Data("not a drawing".utf8)
        guard case .unreadable = AnnotationExport.evaluate(corrupt.encoded()) else { return XCTFail("corrupt drawing is refused") }
    }
}
