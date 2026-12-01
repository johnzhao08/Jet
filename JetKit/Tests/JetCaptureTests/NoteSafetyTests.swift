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

    private let testVault = UUID()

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
