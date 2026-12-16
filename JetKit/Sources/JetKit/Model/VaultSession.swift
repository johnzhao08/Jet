import Foundation
import Observation
import UniformTypeIdentifiers

public enum NoteKind: String, Sendable {
    case ink, markdown

    var fileExtension: String { self == .ink ? "ink" : "md" }

    /// Handwriting first on iPad, typing first on the Mac.
    public static var platformDefault: NoteKind {
        #if os(iOS)
        .ink
        #else
        .markdown
        #endif
    }
}

/// A file or folder in the vault, identified by its path relative to the vault root.
public struct FileNode: Identifiable, Hashable, Sendable {
    public let path: String
    public let isDirectory: Bool
    public var children: [FileNode]?
    /// When the file was last changed (for sorting by date).
    public var modified: Date? = nil

    public var id: String { path }
    public var fileName: String { (path as NSString).lastPathComponent }
    public var fileExtension: String { (path as NSString).pathExtension.lowercased() }
    public var title: String {
        isDirectory || !VaultSession.noteExtensions.contains(fileExtension)
            ? fileName
            : (fileName as NSString).deletingPathExtension
    }
}

public struct NewNoteRequest: Equatable, Sendable {
    public let kind: NoteKind
    public let folder: String
}

public struct SearchHit: Identifiable, Hashable, Sendable {
    public let path: String
    public let snippet: String
    public var id: String { path }
}

public enum SyncState: Equatable {
    case idle
    case syncing
    case failed(String)
}

/// Everything about one open vault: its file tree, selection, and git sync.
@MainActor
@Observable
public final class VaultSession {
    public nonisolated static let noteExtensions: Set<String> = ["md", "markdown", "ink"]

    public let ref: VaultRef
    public let root: URL

    #if os(macOS)
    var wordCountRequest = 0
    #endif

    public var tree: [FileNode] = []
    /// The open note. Remembered per vault so the app reopens where you left off.
    public var selection: String? {
        didSet {
            defaults.set(selection, forKey: key("lastNote"))
            // Opening something makes its folder where new things go again.
            guard selection != oldValue else { return }
            workingFolder = nil
            guard let selection else { return }
            if !navigatingHistory {
                if let oldValue, exists(oldValue) { backPaths.append(oldValue) }
                forwardPaths.removeAll()
            }
            if Self.noteExtensions.contains((selection as NSString).pathExtension.lowercased()), !isDirectory(selection) {
                recentNotes.removeAll { $0 == selection }
                recentNotes.insert(selection, at: 0)
                recentNotes = Array(recentNotes.prefix(50))
                defaults.set(recentNotes, forKey: key("recentNotes"))
            }
        }
    }
    var headingJump: MarkdownHeadingJump?
    var showCommandPalette = false
    var backPaths: [String] = []
    var forwardPaths: [String] = []
    private var navigatingHistory = false
    private(set) var recentNotes: [String] = []
    /// Where each PDF was last scrolled to, in page points from the top. Per device, by vault-relative path.
    private(set) var pdfScroll: [String: CGFloat] = [:]
    /// Paths that moved or were deleted, with the `pdfScrollEpoch` after it: a view's `scrollMemory` made
    /// earlier can no longer save under them.
    private var pdfScrollRetired: [(epoch: Int, path: String)] = []
    private(set) var pdfScrollEpoch = 0
    @ObservationIgnored private var pdfScrollWrite: Task<Void, Never>?
    /// Whether `pdfScroll` has changed since it was last written to defaults.
    @ObservationIgnored private var pdfScrollDirty = false

    func setPDFScroll(_ offset: CGFloat, for path: String) {
        let value = offset > 1 ? offset : nil
        guard pdfScroll[path] != value else { return }
        pdfScroll[path] = value
        pdfScrollDirty = true
        // A debounce: each change restarts the wait.
        pdfScrollWrite?.cancel()
        pdfScrollWrite = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.writePDFScroll()
        }
    }

    /// Writes the positions to this device's defaults now (they are otherwise written shortly after a change).
    func writePDFScroll() {
        pdfScrollWrite?.cancel()
        pdfScrollWrite = nil
        guard pdfScrollDirty else { return }
        pdfScrollDirty = false
        defaults.set(pdfScroll.mapValues { Double($0) }, forKey: key("pdfScroll"))
    }

    func retirePDFScroll(_ path: String) {
        pdfScrollEpoch += 1
        pdfScrollRetired.append((pdfScrollEpoch, path))
    }

    /// Whether a memory made at `epoch` may still save under `path`.
    func canSavePDFScroll(_ path: String, since epoch: Int) -> Bool {
        !pdfScrollRetired.contains { $0.epoch > epoch && Self.covers($0.path, path) }
    }

    /// Drops the positions of these PDFs.
    func forgetPDFScroll(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        paths.forEach(retirePDFScroll)
        for path in paths { pdfScroll[path] = nil }
        pdfScrollDirty = true
        writePDFScroll()
    }

    func navigate(back: Bool) {
        var candidates = back ? backPaths : forwardPaths
        var destination: String?
        while let path = candidates.popLast() {
            if path != selection, exists(path) { destination = path; break }
        }
        if back { backPaths = candidates } else { forwardPaths = candidates }
        guard let destination else { return }
        if let selection {
            if back { forwardPaths.append(selection) } else { backPaths.append(selection) }
        }
        navigatingHistory = true
        openNote(destination)
        navigatingHistory = false
    }

    func remapNavigation(from old: String, to new: String) {
        func remap(_ path: String) -> String {
            path == old || path.hasPrefix(old + "/") ? new + path.dropFirst(old.count) : path
        }
        backPaths = backPaths.map(remap)
        forwardPaths = forwardPaths.map(remap)
        recentNotes = recentNotes.map(remap)
        defaults.set(recentNotes, forKey: key("recentNotes"))
        // Views that were saving to the old path stop (see `scrollMemory(for:)`).
        retirePDFScroll(old)
        for (path, offset) in pdfScroll where remap(path) != path {
            pdfScroll[path] = nil
            pdfScroll[remap(path)] = offset
            pdfScrollDirty = true
        }
        writePDFScroll()
    }

    /// Where new notes and folders go when chosen apart from what's open (the sidebar's Home, or a
    /// click on empty space: back to the top level, with the open note left open). Nil follows `selection`.
    public var workingFolder: String?
    /// Bumped whenever sync rewrote files, so open editors reload.
    public var contentVersion = 0

    public var syncState: SyncState = .idle
    public var lastSync: Date?
    public var lastSyncSummary = ""
    /// A plain-language note about the last sync (an unfinished update, or copies kept), until dismissed.
    public var syncNotice: String?
    /// Sync stopped on purpose to protect the notes; automatic syncs wait until the person taps Sync.
    public private(set) var syncPaused = false
    /// The last sync failed in a way that may clear up by itself (an update cut short, or a brief refusal).
    public private(set) var needsRetry = false
    @ObservationIgnored private var transientFailures = 0
    /// The pause message that replaced the "unfinished update" banner, so a later success can remove it.
    @ObservationIgnored private var pauseBanner: String?
    @ObservationIgnored private var retryAfter = Date.distantPast
    public private(set) var lastConflictPaths: [String] = []
    public var pendingChanges = 0
    public private(set) var remoteURL = ""
    public private(set) var syncSetupError: String?
    public var username: String { didSet { defaults.set(username, forKey: key("username")) } }
    public var autoSync: Bool { didSet { defaults.set(autoSync, forKey: key("autoSync")) } }
    /// How the sidebar orders each folder. Manual follows the order you dragged things into.
    public var sortMode: SortMode = .name {
        didSet {
            guard sortMode != oldValue else { return }
            defaults.set(sortMode.rawValue, forKey: key("sortMode"))
            refreshTree()
        }
    }
    /// Manual order: folder path ("" for the top level) -> names in order. Kept in `.jet/order.json`
    /// so it syncs with the vault.
    @ObservationIgnored var manualOrder: [String: [String]] = [:]

    /// Lowercased note title -> relative path.
    public private(set) var notesByTitle: [String: String] = [:]
    /// Links, tags and aliases across the vault's Markdown notes.
    public private(set) var index = LinkIndex()
    /// Bumped each time `index` is rebuilt.
    public private(set) var indexVersion = 0
    /// The sidebar's search field. Tapping a `#tag` in a note fills it with that tag.
    public var sidebarQuery = ""
    /// Bumped each time a tapped tag asks for the sidebar, even for the tag already searched.
    public private(set) var sidebarReveal = 0
    /// A note waiting for its name in the "New note" prompt (iPad).
    public var pendingNewNote: NewNoteRequest?

    @ObservationIgnored private var editors: [UUID: any NoteEditor] = [:]
    /// Edits whose window closed while neither the note nor a recovery record could hold them. They keep
    /// blocking quit, closing the vault, rename and move until they are stored, adopted or discarded.
    public private(set) var unprotectedEdits: [PendingEdit] = []
    /// Changes when an editor registers or goes away, so views that depend on `claimedRecordIDs` refresh.
    private var claimRevision = 0
    /// Recovery records whose note is gone from the vault (moved or deleted by something else).
    public private(set) var strandedRecords: [RecoveryRecord] = []
    /// Whether the vault window should ask what to do with `strandedRecords`.
    public var asksAboutStrandedRecords = false
    @ObservationIgnored private var lastLocalWrite = Date.distantPast
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    #if os(macOS)
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var externalChangeTask: Task<Void, Never>?
    #endif
    @ObservationIgnored private var indexGeneration = 0
    @ObservationIgnored private let indexStore: VaultIndexStore
    @ObservationIgnored private var lookup = VaultLinks(paths: [])

    private func key(_ name: String) -> String { "vault.\(ref.id.uuidString).\(name)" }

    public init(ref: VaultRef) {
        self.ref = ref
        self.root = ref.url
        self.indexStore = VaultIndexStore(root: ref.url)
        self.username = UserDefaults.standard.string(forKey: "vault.\(ref.id.uuidString).username") ?? ""
        self.autoSync = UserDefaults.standard.object(forKey: "vault.\(ref.id.uuidString).autoSync") as? Bool ?? true
        self.sortMode = (UserDefaults.standard.string(forKey: "vault.\(ref.id.uuidString).sortMode")).flatMap(SortMode.init) ?? .name
        self.recentNotes = UserDefaults.standard.stringArray(forKey: "vault.\(ref.id.uuidString).recentNotes") ?? []
        let savedScroll = UserDefaults.standard.dictionary(forKey: "vault.\(ref.id.uuidString).pdfScroll") as? [String: Double]
        self.pdfScroll = (savedScroll ?? [:]).mapValues { CGFloat($0) }
        self.lastConflictPaths = UserDefaults.standard.stringArray(forKey: "vault.\(ref.id.uuidString).lastConflicts") ?? []
        self.manualOrder = Self.loadOrder(root: ref.url)
        migrateRemoteApproval()
        _ = try? checkSyncSetup()
        refreshTree()
        refreshStatus()
        #if os(macOS)
        // Notes changed by other programs (an AI assistant, a text editor, git) show up right away.
        watcher = FolderWatcher(path: root.path) { [weak self] in
            MainActor.assumeIsolated { self?.folderChanged() }
        }
        #endif
        if let last = UserDefaults.standard.string(forKey: "vault.\(ref.id.uuidString).lastNote"), exists(last) {
            selection = last
        }
        refreshStrandedRecords()
    }

    #if os(macOS)
    private func folderChanged() {
        externalChangeTask?.cancel()
        externalChangeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.refreshTree()
            // Open editors reload only if the file differs from what they last saved, so Jet's own
            // saves don't disturb typing.
            self.contentVersion += 1
            self.refreshStatus()
        }
    }
    #endif

    // MARK: Files

    public func url(for path: String) -> URL { root.appendingPathComponent(path) }

    public func location(for path: String) -> NoteLocation {
        NoteLocation(vaultID: ref.id, root: root, relativePath: path)
    }

    public func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url(for: path).path, isDirectory: &isDir) && isDir.boolValue
    }

    public func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: url(for: path).path)
    }

    nonisolated static func scan(root: URL, relative: String) -> [FileNode] {
        let fm = FileManager.default
        let directory = relative.isEmpty ? root : root.appendingPathComponent(relative)
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        var nodes: [FileNode] = []
        for name in names where !name.hasPrefix(".") {
            let child = relative.isEmpty ? name : relative + "/" + name
            let url = directory.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .contentModificationDateKey])
            guard values?.isSymbolicLink != true else { continue }
            let modified = values?.contentModificationDate
            if isDir.boolValue {
                nodes.append(FileNode(path: child, isDirectory: true, children: scan(root: root, relative: child), modified: modified))
            } else {
                nodes.append(FileNode(path: child, isDirectory: false, children: nil, modified: modified))
            }
        }
        return nodes.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
        }
    }

    nonisolated static func flatten(_ nodes: [FileNode]) -> [FileNode] {
        nodes.flatMap { node in node.isDirectory ? flatten(node.children ?? []) : [node] }
    }

    public var allNotes: [FileNode] {
        Self.flatten(tree).filter { Self.noteExtensions.contains($0.fileExtension) }
    }

    public func refreshTree() {
        tree = arranged(Self.scan(root: root, relative: ""), in: "")
        if let selected = selection, !exists(selected) { selection = nil }

        var titles: [String: String] = [:]
        for note in allNotes where titles[note.title.lowercased()] == nil {
            titles[note.title.lowercased()] = note.path
        }
        notesByTitle = titles
        lookup = VaultLinks(paths: Self.flatten(tree).map(\.path), aliases: index.aliases)
        rebuildIndex()
    }

    /// Reconciles changed note files against the saved index after edits settle.
    public func rebuildIndex(after delay: Duration = .zero) {
        indexTask?.cancel()
        indexGeneration += 1
        let generation = indexGeneration
        let root = root
        let paths = Self.flatten(tree).map(\.path)
        // Reading handwriting takes the CPU and the Neural Engine: below the Pencil's ink, never alongside it.
        indexTask = Task(priority: .utility) {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let built = await indexStore.update(root: root, paths: paths)
            guard generation == indexGeneration else { return }
            index = built
            lookup.aliases = built.aliases
            indexVersion += 1
        }
    }

    /// True for any directory entry, including a dangling symlink, which `fileExists` reports as absent.
    private func entryExists(_ path: String) -> Bool {
        var info = stat()
        return lstat(url(for: path).path, &info) == 0
    }

    private enum Presence { case present, absent, unknown }

    /// Like `entryExists`, but only ENOENT/ENOTDIR confirm absence; any other lstat failure (a parent
    /// without search permission, say) is `unknown` and must never be treated as removed.
    private func presence(_ path: String) -> Presence {
        var info = stat()
        if lstat(url(for: path).path, &info) == 0 { return .present }
        return errno == ENOENT || errno == ENOTDIR ? .absent : .unknown
    }

    func uniquePath(folder: String, base: String, ext: String) -> String {
        var candidate = base
        var counter = 2
        while true {
            let name = ext.isEmpty ? candidate : "\(candidate).\(ext)"
            let path = folder.isEmpty ? name : "\(folder)/\(name)"
            if !entryExists(path) { return path }
            candidate = "\(base) \(counter)"
            counter += 1
        }
    }

    /// The folder a new item should land in, given what is selected.
    public var targetFolder: String {
        if let workingFolder { return workingFolder }
        guard let selected = selection else { return "" }
        return isDirectory(selected) ? selected : (selected as NSString).deletingLastPathComponent
    }

    @discardableResult
    public func createNote(kind: NoteKind, in folder: String? = nil, named name: String = "Untitled") -> String? {
        let folder = folder ?? targetFolder
        let path = uniquePath(folder: folder, base: name, ext: kind.fileExtension)
        let data = kind == .ink ? InkDocument().encoded() : Data()
        do {
            let destination = try root.vaultFile(path, allowInternalSymlinks: true)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .withoutOverwriting)
        } catch { return nil }
        didWriteFile()
        refreshTree()
        openNote(path)
        return path
    }

    /// Starts a new note from a button or shortcut. On iPad this asks for a name first;
    /// on the Mac the note is created right away as "Untitled" and renamed by editing its title.
    public func requestNewNote(kind: NoteKind, in folder: String? = nil) {
        #if os(iOS)
        pendingNewNote = NewNoteRequest(kind: kind, folder: folder ?? targetFolder)
        #else
        createNote(kind: kind, in: folder)
        #endif
    }

    /// Finishes a `requestNewNote`; an empty name means "Untitled".
    public func createPendingNote(named name: String) {
        guard let request = pendingNewNote else { return }
        pendingNewNote = nil
        var clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        while clean.hasPrefix(".") { clean.removeFirst() }
        createNote(kind: request.kind, in: request.folder, named: clean.isEmpty ? "Untitled" : clean)
    }

    /// Creates a folder (renamed "Name 2", "Name 3"… if taken) and returns its path.
    @discardableResult
    public func createFolder(in folder: String? = nil, named name: String = "New Folder") -> String? {
        var clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        while clean.hasPrefix(".") { clean.removeFirst() }
        let path = uniquePath(folder: folder ?? targetFolder, base: clean.isEmpty ? "New Folder" : clean, ext: "")
        do {
            try FileManager.default.createDirectory(at: url(for: path), withIntermediateDirectories: true)
            // Git doesn't track empty folders; a hidden placeholder lets the new folder sync right away.
            try Data().write(to: url(for: path).appendingPathComponent(".gitkeep"))
        } catch { return nil }
        didWriteFile()
        refreshTree()
        return path
    }

    public func rename(_ path: String, to newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, !clean.hasPrefix(".") else { return }
        guard flushEditorsForRelocation() else { return }
        let folder = (path as NSString).deletingLastPathComponent
        let ext = isDirectory(path) ? "" : (path as NSString).pathExtension
        let name = ext.isEmpty ? clean : "\(clean).\(ext)"
        let newPath = folder.isEmpty ? name : "\(folder)/\(name)"
        guard newPath != path, !exists(newPath) else { return }
        _ = relocate(path, to: newPath)
    }

    /// Moves a file or folder into `folder` ("" is the vault's top level), renamed "Name 2" if the
    /// name is taken there. A PDF's annotations go with it; an open note stays open. Returns the new path.
    @discardableResult
    public func move(_ path: String, into folder: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        guard exists(path), parent != folder, folder != path, !folder.hasPrefix(path + "/"),
              folder.isEmpty || isDirectory(folder) else { return nil }
        guard flushEditorsForRelocation() else { return nil }
        let name = (path as NSString).lastPathComponent
        let ext = isDirectory(path) ? "" : (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let newPath = uniquePath(folder: folder, base: base, ext: ext)
        return relocate(path, to: newPath)
    }

    private func relocate(_ path: String, to newPath: String) -> String? {
        let selected = selection
        do {
            // Under the vault lock, so a checkout or a note save cannot interleave with the move.
            try VaultIO.forVault(path: root.path).lock.withLock {
                try VaultRelocation.move(root: root, from: path, to: newPath)
            }
        } catch {
            fileOperationError = error.localizedDescription
            return nil
        }
        // Recovery records follow their notes (a failure leaves a stranded record, which the vault offers
        // to restore as a new note); open editors are stopped (they are clean after the flush) and the one
        // on screen is replaced as the selection follows the move.
        for (old, new) in [(path, newPath), (Self.annotationsPath(for: path), Self.annotationsPath(for: newPath))] {
            rekeyRecords(from: old, to: new)
        }
        detachEditors(under: path)
        navigatingHistory = true
        defer { navigatingHistory = false }
        remapNavigation(from: path, to: newPath)
        contentVersion += 1
        orderRenamed(from: path, to: newPath)
        didWriteFile()
        refreshTree()
        if let selected {
            if selected == path { selection = newPath }
            else if selected.hasPrefix(path + "/") { selection = newPath + selected.dropFirst(path.count) }
            else { selection = selected }
        }
        return newPath
    }

    /// Copies only what's in a file or folder: not its owner, permissions, locks or access rules,
    /// which would come along with a plain copy and can make the copy impossible to delete.
    nonisolated static func copyContents(of source: URL, to destination: URL) throws {
        let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_RECURSIVE | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        guard copyfile(source.path, destination.path, nil, flags) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: destination)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    /// Deletes a file or folder even when it carries access rules that forbid deleting (for example
    /// a copy of ~/Downloads made by an older Jet): those rules are cleared first.
    nonisolated static func forceRemove(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            let fm = FileManager.default
            var paths = [url.path]
            if let items = fm.enumerator(atPath: url.path) {
                while let item = items.nextObject() as? String { paths.append(url.appendingPathComponent(item).path) }
            }
            for path in paths {
                if let empty = acl_init(0) {
                    acl_set_file(path, ACL_TYPE_EXTENDED, empty)
                    acl_free(UnsafeMutableRawPointer(empty))
                }
                chflags(path, 0)
                chmod(path, 0o755)
            }
            try fm.removeItem(at: url)
        }
    }

    /// How `delete` removes a file or folder. Tests replace it to make removal fail partway.
    nonisolated(unsafe) static var removeItem: (URL) throws -> Void = { try VaultSession.forceRemove($0) }

    static func covers(_ target: String, _ path: String) -> Bool {
        path == target || path.hasPrefix(target + "/")
    }

    private func relativePath(of file: URL) -> String? {
        let base = root.standardizedFileURL.path + "/"
        let path = file.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
    }

    /// Deletes a file or folder (and a PDF's annotations). Editors and recovery records are dropped only
    /// for what is really gone: when removal fails, the open note keeps its edit and saves normally later.
    public func delete(_ path: String) {
        let targets = [path, Self.annotationsPath(for: path)]
        func covered(_ p: String) -> Bool { targets.contains { Self.covers($0, p) } }
        let openEditors = editors.values.compactMap { editor in relativePath(of: editor.url).map { (editor, $0) } }.filter { covered($0.1) }
        let records = NoteRecovery.records(vaultID: ref.id).filter { covered($0.relativePath) }
        let parked = unprotectedEdits.filter { covered($0.relativePath) }
        let known = Set(targets + openEditors.map(\.1) + records.map(\.relativePath) + parked.map(\.relativePath))
        var before: [String: Presence] = [:]
        for item in known { before[item] = presence(item) }

        var firstError: Error?
        VaultIO.forVault(path: root.path).lock.withLock {
            for target in targets where before[target] != .absent {
                // The annotations go only once the document itself is confirmed gone: a failed delete must
                // not leave the user with a PDF and no annotations.
                if target != path, presence(path) != .absent { continue }
                do { try Self.removeItem(url(for: target)) } catch { firstError = firstError ?? error }
            }
        }
        let pathGone = presence(path) == .absent
        // Only a confirmed present-then-absent change counts as removed; a path that was uninspectable
        // before is cleared only when the whole delete target is gone (or it is a target we tried to remove).
        func removed(_ item: String) -> Bool {
            presence(item) == .absent && (pathGone || before[item] == .present || (targets.contains(item) && before[item] == .unknown))
        }

        for (editor, relative) in openEditors where removed(relative) { editor.detach() }
        for record in records where removed(record.relativePath) { NoteRecovery.remove(id: record.id, vaultID: ref.id) }
        unprotectedEdits.removeAll { covered($0.relativePath) && removed($0.relativePath) }
        strandedRecords.removeAll { covered($0.relativePath) && removed($0.relativePath) }
        if let selected = selection, covered(selected), presence(selected) == .absent { selection = nil }
        if pathGone { orderRenamed(from: path, to: nil); retirePDFScroll(path) }
        // Positions of whatever is confirmed gone, even when the rest of the delete failed.
        forgetPDFScroll(pdfScroll.keys.filter { Self.covers(path, $0) && presence($0) == .absent })
        if firstError == nil, presence(path) == .unknown {
            firstError = CocoaError(.fileReadNoPermission)
        }
        if let firstError { fileOperationError = "Jet couldn’t delete everything: \(firstError.localizedDescription)" }
        didWriteFile()
        refreshTree()
    }

    // MARK: Attachments

    public nonisolated static let attachmentsFolder = "Attachments"

    /// Saves a picked or pasted picture in `Attachments/` and returns its path. `name` is a suggested
    /// file name (without extension); pictures with no name of their own get a dated one.
    public func addImage(_ data: Data, type: UTType?, named name: String? = nil) -> String? {
        guard let prepared = ImageFiles.prepareForVault(data, type: type) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var base = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "Image \(formatter.string(from: Date()))" }
        let path = uniquePath(folder: Self.attachmentsFolder, base: base, ext: prepared.ext)
        do {
            let destination = try root.vaultFile(path, allowInternalSymlinks: true)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try prepared.data.write(to: destination, options: .withoutOverwriting)
        } catch { return nil }
        didWriteFile()
        refreshTree()
        return path
    }

    /// GitHub refuses files over 100 MB, which would stop the vault syncing; it warns from 50 MB.
    public nonisolated static let largeFileWarning = 50_000_000
    public nonisolated static let largestSyncableFile = 100_000_000

    /// Files waiting on a decision because some are big (see `requestImport`).
    public struct ImportReview: Identifiable, Sendable {
        public let id = UUID()
        public var folder: String
        public var normal: [URL]
        public var large: [(url: URL, size: Int)]
        public var tooLarge: [(url: URL, size: Int)]
        /// Things Jet won't take at all, with why (apps, unreadable folders, the vault itself…).
        public var refused: [(url: URL, reason: String)] = []
    }

    /// Folders bigger than this many files aren't imported: that's a dump of something, not notes.
    public nonisolated static let largestImportedFolder = 1000

    /// What an import candidate is, before anything is copied.
    enum ImportCheck: Equatable {
        case ok(size: Int)
        case refused(String)
    }

    /// Checks a file or folder from elsewhere: it must be readable, not an app or other bundle, not
    /// contain the vault, and (for folders) hold a sane number of plain files.
    nonisolated static func check(_ url: URL, vaultRoot: URL) -> ImportCheck {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey,
                                         .totalFileSizeKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return .refused("Jet can't read it") }
        if values.isPackage == true { return .refused("apps and other bundles can't go in a vault") }
        if values.isSymbolicLink == true || values.isAliasFile == true { return .refused("it's a shortcut to something else") }
        guard values.isDirectory == true else { return .ok(size: values.totalFileSize ?? values.fileSize ?? 0) }

        let source = url.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let root = vaultRoot.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        if root.hasPrefix(source) || source.hasPrefix(root) { return .refused("it contains this vault") }
        // macOS keeps some folders (Downloads, Desktop…) private unless you allow it; a folder Jet
        // can't list would come in empty.
        guard (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil else {
            return .refused("Jet isn't allowed to read that folder; drag in the files themselves")
        }
        var total = 0, count = 0
        let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                                   options: [], errorHandler: { _, _ in false })
        while let item = items?.nextObject() as? URL {
            guard let itemValues = try? item.resourceValues(forKeys: keys) else { return .refused("Jet can't read everything in it") }
            if itemValues.isPackage == true { return .refused("it contains apps or other bundles") }
            if itemValues.isDirectory != true {
                count += 1
                total += itemValues.totalFileSize ?? itemValues.fileSize ?? 0
            }
            if count > largestImportedFolder { return .refused("it has more than \(largestImportedFolder) files") }
        }
        return .ok(size: total)
    }

    /// Imports that need the user's say-so: shown by the vault window.
    public var importReview: ImportReview?
    public var fileOperationError: String?

    /// Imports files, checking sizes first: anything over 100 MB is refused (git sync would fail on
    /// it), and 50–100 MB files are only imported once the user confirms.
    public func requestImport(_ urls: [URL], into folder: String? = nil) {
        let folder = folder ?? targetFolder
        var review = ImportReview(folder: folder, normal: [], large: [], tooLarge: [])
        for url in urls {
            switch Self.check(url, vaultRoot: root) {
            case .refused(let reason): review.refused.append((url, reason))
            case .ok(let size) where size > Self.largestSyncableFile: review.tooLarge.append((url, size))
            case .ok(let size) where size > Self.largeFileWarning: review.large.append((url, size))
            case .ok: review.normal.append(url)
            }
        }
        if review.large.isEmpty && review.tooLarge.isEmpty && review.refused.isEmpty {
            finishImport(review.normal, into: folder)
        } else {
            importReview = review
        }
    }

    /// Completes an `importReview`, with or without its large files.
    public func resolveImport(includeLarge: Bool) {
        guard let review = importReview else { return }
        importReview = nil
        finishImport(review.normal + (includeLarge ? review.large.map(\.url) : []), into: review.folder)
    }

    private func finishImport(_ urls: [URL], into folder: String) {
        guard !urls.isEmpty else { return }
        importFiles(urls, into: folder)
        // Copies iPadOS left in Documents/Inbox, or that a drop made in the temporary folder.
        let inbox = AppModel.vaultsDirectory.appendingPathComponent("Inbox").standardizedFileURL.path + "/"
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("JetDrops").standardizedFileURL.path + "/"
        for url in urls where url.standardizedFileURL.path.hasPrefix(inbox) || url.standardizedFileURL.path.hasPrefix(temporary) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Copies files from elsewhere (Files, another app, Finder) into `folder`, keeping their names
    /// (made unique), and opens the last one. Returns the new paths.
    @discardableResult
    public func importFiles(_ urls: [URL], into folder: String? = nil) -> [String] {
        let folder = folder ?? targetFolder
        var added: [String] = []
        for source in urls {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            var base = source.deletingPathExtension().lastPathComponent
            while base.hasPrefix(".") { base.removeFirst() }
            if base.isEmpty { base = "Imported" }
            let path = uniquePath(folder: folder, base: base, ext: source.pathExtension)
            do {
                try FileManager.default.createDirectory(at: url(for: folder), withIntermediateDirectories: true)
                // Coordinated, so files still downloading from iCloud or another provider arrive whole.
                var coordinationError: NSError?
                var copyError: Error?
                NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
                    do { try Self.copyContents(of: readable, to: self.url(for: path)) } catch { copyError = error }
                }
                if let error = coordinationError ?? copyError { throw error }
                added.append(path)
            } catch {
                continue
            }
        }
        guard !added.isEmpty else { return [] }
        didWriteFile()
        refreshTree()
        if let last = added.last { openNote(last) }
        return added
    }

    /// How a note should name a file in a `![[…]]` embed: just its file name when that's unique in
    /// the vault (like Obsidian), otherwise its full path.
    public func linkTarget(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let sameName = Self.flatten(tree).filter { $0.fileName.lowercased() == name.lowercased() }
        return sameName.count <= 1 ? name : path
    }

    // MARK: Links & tags

    /// The note a link target names: its title, or one of its `aliases`.
    public func path(forTitle title: String) -> String? {
        notesByTitle[title.lowercased()] ?? index.aliases[title.lowercased()]
    }

    /// Opens the note a `[[wikilink]]` points at, creating it next to the current note if it does not exist.
    public func openLink(_ target: String) {
        let parts = target.components(separatedBy: "#")
        let name = parts[0].trimmingCharacters(in: .whitespaces)
        let heading = parts.dropFirst().joined(separator: "#")
        let destination: String?
        if name.isEmpty {
            destination = selection
        } else if let path = resolve(name, from: selection) {
            destination = path
        } else {
            let bare = Self.noteExtensions.contains((name as NSString).pathExtension.lowercased())
                ? (name as NSString).deletingPathExtension : name
            destination = createNote(kind: .markdown, named: (bare as NSString).lastPathComponent)
        }
        if let destination {
            openNote(destination)
            headingJump = heading.isEmpty ? nil : MarkdownHeadingJump(path: destination, heading: heading)
        }
    }

    public func resolve(_ target: String, from source: String? = nil) -> String? {
        lookup.resolve(target, from: source)
    }

    /// Notes with this tag or one nested under it (`#project` also finds `#project/jet`).
    public func notes(taggedWith tag: String) -> [String] {
        let tag = String(tag.drop { $0 == "#" }).lowercased()
        guard !tag.isEmpty else { return [] }
        var seen = Set<String>()
        return index.tags
            .filter { $0.key == tag || $0.key.hasPrefix(tag + "/") }
            .flatMap(\.value)
            .filter { seen.insert($0).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Every tag in the vault with how many notes use it, alphabetically.
    public var allTags: [(name: String, count: Int)] {
        index.tags
            .map { (name: index.tagNames[$0.key] ?? $0.key, count: $0.value.count) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Notes that mention this note's title or an alias as plain text, without linking to it.
    public func unlinkedMentions(of path: String) async -> [SearchHit] {
        await indexTask?.value
        let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        // Longest first, so "Jet app" wins over "Jet" when both would match.
        let names = ([title] + (index.noteAliases[path] ?? [])).sorted { $0.count > $1.count }
        let linked = Set(index.backlinks[path] ?? [])
        let candidates = allNotes.filter { $0.path != path && !linked.contains($0.path) }
        let indexedText = index.text
        return await Task.detached(priority: .utility) {
            var hits: [SearchHit] = []
            for note in candidates {
                if Task.isCancelled { return [] }
                guard let text = indexedText[note.path] else { continue }
                for name in names {
                    guard let range = NoteSyntax.unlinkedMentionRanges(of: name, in: text).first else { continue }
                    let line = (text as NSString).lineRange(for: range)
                    let snippet = (text as NSString).substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
                    hits.append(SearchHit(path: note.path, snippet: snippet))
                    break
                }
            }
            return hits.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }.value
    }

    /// Turns the first plain-text mention of `target`'s title (or an alias) in `source` into a link.
    public func linkMention(in source: String, to target: String) {
        guard (source as NSString).pathExtension.lowercased() != "ink" else { return }
        flushEditors()
        let title = ((target as NSString).lastPathComponent as NSString).deletingPathExtension
        let url = url(for: source)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for name in ([title] + (index.noteAliases[target] ?? [])).sorted(by: { $0.count > $1.count }) {
            if let linked = NoteSyntax.linkingFirstMention(of: name, in: text) {
                guard (try? linked.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
                didWriteFile()
                contentVersion += 1
                rebuildIndex()
                return
            }
        }
    }

    // MARK: Daily notes

    public nonisolated static let dailyFolder = "Daily"
    public nonisolated static let dailyTemplate = "Templates/Daily.md"

    /// Opens the note for `date` in `Daily/`, creating it (from `Templates/Daily.md` if there is one).
    public func openDailyNote(for date: Date = .now) {
        openPeriodicNote(.daily, for: date)
    }

    enum Period: String, CaseIterable {
        case daily = "Daily", weekly = "Weekly", monthly = "Monthly"

        func title(for date: Date) -> String {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.calendar = Calendar(identifier: .iso8601)
            switch self {
            case .daily: format.dateFormat = "yyyy-MM-dd"
            case .monthly: format.dateFormat = "yyyy-MM"
            case .weekly:
                var iso = Calendar(identifier: .iso8601)
                iso.timeZone = .current
                return String(format: "%04d-W%02d", iso.component(.yearForWeekOfYear, from: date),
                              iso.component(.weekOfYear, from: date))
            }
            return format.string(from: date)
        }
    }


    func openPeriodicNote(_ period: Period, for date: Date = .now) {
        let title = period.title(for: date)
        let path = "\(period.rawValue)/\(title).md"
        if !exists(path) {
            let template = "Templates/\(period.rawValue).md"
            guard writeTemplate(exists(template) ? template : nil, to: path, title: title, date: date) else { return }
        }
        openNote(path)
    }

    func createFromTemplate(_ template: String, named name: String) -> Bool {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let path = uniquePath(folder: targetFolder, base: base.isEmpty ? "Untitled" : base, ext: "md")
        let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard writeTemplate(template, to: path, title: title, date: .now) else { return false }
        openNote(path)
        return true
    }

    func writeTemplate(_ template: String?, to path: String, title: String, date: Date) -> Bool {
        do {
            flushEditors()
            let destination = try root.vaultFile(path)
            let directory = destination.deletingLastPathComponent()
            let source = try template.map { try String(contentsOf: root.vaultFile($0), encoding: .utf8) } ?? ""
            let text = source.replacingOccurrences(of: "{{date}}", with: Period.daily.title(for: date))
                .replacingOccurrences(of: "{{weekday}}", with: date.formatted(.dateTime.weekday(.wide)))
                .replacingOccurrences(of: "{{title}}", with: title)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: destination, options: .withoutOverwriting)
            didWriteFile()
            refreshTree()
            return true
        } catch {
            fileOperationError = error.localizedDescription
            return false
        }
    }

    /// The day a daily note is for, if `path` is one.
    public nonisolated static func dailyDate(of path: String) -> Date? {
        guard (path as NSString).deletingLastPathComponent == dailyFolder else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: ((path as NSString).lastPathComponent as NSString).deletingPathExtension)
    }

    // MARK: Search

    /// Bumped each time a note is opened from the sidebar, even if it was already selected.
    public private(set) var noteOpens = 0

    /// Opens a note the user asked for (sidebar, search, link, Quick Open), also in the compact layout.
    public func openNote(_ path: String) {
        selection = path
        // A folder has no detail to show: compact width stays on the file list.
        if !isDirectory(path) { noteOpens += 1 }
    }

    /// Fills the sidebar search with `#tag` and asks the window to show the sidebar.
    public func showTag(_ tag: String) {
        sidebarQuery = "#" + tag
        sidebarReveal += 1
    }

    /// Full-text search of note titles and Markdown. A query starting with `#` lists notes with that tag.
    public func search(_ query: String) async -> [SearchHit] {
        // Search the last published index right away; only the first search waits for it.
        if indexVersion == 0 { await indexTask?.value }
        guard !Task.isCancelled else { return [] }
        let snapshot = index, notes = allNotes
        return await Task.detached(priority: .userInitiated) { snapshot.search(query, notes: notes) }.value
    }

    // MARK: Editors

    /// Open editors register so the session can save them, stop them when their file is deleted or
    /// moved, and tell which recovery records they already hold.
    public func register(_ editor: any NoteEditor) -> UUID {
        let id = UUID()
        editors[id] = editor
        claimRevision &+= 1
        return id
    }

    /// An editor appeared: registers it, then gives it the unprotected edit of its note if a closed window
    /// left one, or else offers the recovery records nobody else holds.
    public func editorAppeared(_ editor: any NoteEditor) -> UUID {
        let id = register(editor)
        if let edit = unprotectedEdits.first(where: { $0.relativePath == editor.relativePath }) {
            // Parked until an editor really takes it: a refused adoption keeps the edit (and the quit guard).
            if editor.adopt(edit) { if let i = unprotectedEdits.firstIndex(of: edit) { unprotectedEdits.remove(at: i) } }
        } else {
            editor.checkForRecovery(excluding: claimedRecordIDs)
        }
        return id
    }

    public func unregisterEditor(_ id: UUID?) {
        if let id { editors[id] = nil; claimRevision &+= 1 }
    }

    /// An editor went away: saves it, and when neither the note nor a recovery record could take the edit,
    /// keeps the edit here so it is not lost with the window.
    public func editorClosed(_ id: UUID?) {
        guard let id, let editor = editors[id] else { return }
        if editor.saveNow(allowCreate: false) == .unprotected, let edit = editor.pendingEdit {
            unprotectedEdits.append(edit)
        }
        editors[id] = nil
        claimRevision &+= 1
    }

    /// Removes and returns the unprotected edit kept for a note.
    public func takeUnprotected(_ relativePath: String) -> PendingEdit? {
        guard let index = unprotectedEdits.firstIndex(where: { $0.relativePath == relativePath }) else { return nil }
        return unprotectedEdits.remove(at: index)
    }

    /// Recovery records an open editor or a kept edit already holds, which no other editor should offer.
    public var claimedRecordIDs: Set<UUID> {
        _ = claimRevision
        return Set(editors.values.compactMap(\.recordID) + unprotectedEdits.compactMap(\.recordID))
    }

    /// The offers `editor` should show: its own, minus records another window has since claimed.
    public func visibleOffers(for editor: any NoteEditor) -> [RecoveryOffer] {
        let held = claimedRecordIDs
        // A record that was restored or discarded elsewhere is gone from disk; a stale cached offer must not return.
        return editor.recoveryOffers.filter { !held.contains($0.id) && NoteRecovery.exists(id: $0.id, vaultID: ref.id) }
    }

    /// Tries again to store the kept edits as recovery records.
    private func retryUnprotectedEdits() {
        unprotectedEdits.removeAll { edit in
            let id = edit.recordID ?? UUID()
            let record = RecoveryRecord(id: id, vaultID: ref.id, relativePath: edit.relativePath, base: edit.base,
                                        content: edit.content, reason: "The window closed before the note could be saved.",
                                        created: edit.created ?? Date())
            return (try? NoteRecovery.store(record)) != nil
        }
    }

    /// Saves every open editor and retries storing kept edits. Returns the worst result: `.clean` when
    /// everything is on disk, `.unprotected` when some edit is only in memory.
    @discardableResult
    public func flushEditors() -> SaveOutcome {
        writePDFScroll()
        let outcomes = editors.values.map { $0.saveNow(allowCreate: false) }
        retryUnprotectedEdits()
        return (outcomes + [unprotectedEdits.isEmpty ? .clean : .unprotected]).max() ?? .clean
    }

    /// Saves everything and returns the notes whose edits are still only in memory (they block quitting).
    public func protectEdits() -> [String] {
        writePDFScroll()
        var names: [String] = []
        for editor in editors.values where editor.saveNow(allowCreate: false) == .unprotected {
            names.append(editor.pendingEdit?.relativePath ?? editor.url.lastPathComponent)
        }
        retryUnprotectedEdits()
        return names + unprotectedEdits.map(\.relativePath)
    }

    /// Before a move or rename: saves everything, and refuses (telling the user) when that fails.
    private func flushEditorsForRelocation() -> Bool {
        guard flushEditors() == .clean, unprotectedEdits.isEmpty else {
            fileOperationError = "Jet couldn’t save your changes to an open note, so nothing was moved. Fix the problem shown at the top of the note, then try again."
            return false
        }
        return true
    }

    /// Points the recovery records of a note or folder that moved at its new path.
    private func rekeyRecords(from old: String, to new: String) {
        for record in NoteRecovery.records(vaultID: ref.id) where Self.covers(old, record.relativePath) {
            var moved = record
            moved.relativePath = new + record.relativePath.dropFirst(old.count)
            try? NoteRecovery.store(moved)
        }
    }

    // MARK: Stranded records

    /// Finds recovery records whose note no longer exists, and asks about them.
    public func refreshStrandedRecords() {
        let held = claimedRecordIDs
        strandedRecords = NoteRecovery.records(vaultID: ref.id).filter { record in
            guard !held.contains(record.id) else { return false }
            // Annotations belong to their PDF: once it is gone they are stranded, even when the sidecar
            // was never written (its first save failed) or was left behind hidden by an outside move.
            if let owner = Self.annotatedDocumentPath(for: record.relativePath) { return presence(owner) == .absent }
            guard record.base != .absent else { return false }
            return presence(record.relativePath) == .absent
        }
        asksAboutStrandedRecords = !strandedRecords.isEmpty
    }

    /// Writes each stranded record next to where its note was, as a new note, and removes the record.
    public func restoreStrandedRecords() {
        var failure: Error?
        for record in strandedRecords {
            do {
                // A PDF's hidden annotation sidecar is restored as a visible `Name (recovered annotations …).ink`.
                let annotations = Self.visibleAnnotationsPath(for: record.relativePath)
                let destination = try root.vaultFile(annotations ?? record.relativePath, allowInternalSymlinks: true)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let word = annotations == nil ? "recovered" : "recovered annotations"
                let stamp = SyncEngine.conflictSuffix().replacingOccurrences(of: "conflict", with: word)
                try NoteFile.writeSibling(record.content, beside: destination, suffix: stamp)
                NoteRecovery.remove(id: record.id, vaultID: ref.id)
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { fileOperationError = "Jet couldn’t restore every kept note: \(failure.localizedDescription)" }
        didWriteFile()
        refreshTree()
        refreshStrandedRecords()
    }

    public func discardStrandedRecords() {
        for record in strandedRecords { NoteRecovery.remove(id: record.id, vaultID: ref.id) }
        refreshStrandedRecords()
    }

    /// Tells open editors of `path`, what is inside it, and its annotation file to drop their pending
    /// state and never save again.
    public func detachEditors(under path: String) {
        let targets = [path, Self.annotationsPath(for: path)].map { url(for: $0).standardizedFileURL.path }
        for editor in editors.values {
            let file = editor.url.standardizedFileURL.path
            if targets.contains(where: { file == $0 || file.hasPrefix($0 + "/") }) { editor.detach() }
        }
    }

    public func didWriteFile() {
        lastLocalWrite = Date()
        if pendingChanges == 0 { pendingChanges = 1 }
        rebuildIndex(after: .seconds(1))
    }

    // MARK: Sync

    public var hasRemote: Bool { !remoteURL.isEmpty }

    public var token: String {
        get { Keychain.get(ref.id.uuidString) ?? "" }
        set { Keychain.set(newValue, for: ref.id.uuidString) }
    }

    /// Vaults from before remote approval existed get no approval. Jet never stored the remote outside
    /// `.git/config` (the keychain item and defaults hold only the token, username and flags), so nothing
    /// independent says the current origin is the one the user chose. One confirmation in Sync settings
    /// binds the stored token to the exact URLs.
    private func migrateRemoteApproval() {
        guard defaults.stringArray(forKey: key("approvedRemotes")) == nil else { return }
        defaults.set([String](), forKey: key("approvedRemotes"))
    }

    private func checkSyncSetup() throws -> GitRemoteEndpoints? {
        do {
            let repo = GitRepository.isRepository(at: root.path) ? try GitRepository.open(at: root.path) : nil
            remoteURL = repo?.remoteURL ?? ""
            let endpoints = try repo?.remoteEndpoints()
            if let endpoints {
                try endpoints.requireApproval(defaults.stringArray(forKey: key("approvedRemotes")) == endpoints.urls)
            }
            syncSetupError = nil
            return endpoints
        } catch {
            syncSetupError = error.localizedDescription
            syncState = .failed(error.localizedDescription)
            throw error
        }
    }

    func proposedRemote(_ url: String) throws -> GitRemoteEndpoints {
        let endpoint = try GitRemoteURL(url)
        return try GitRepository.openOrCreate(at: root.path).proposedRemote(endpoint)
    }

    func isApproved(_ endpoints: GitRemoteEndpoints) -> Bool {
        defaults.stringArray(forKey: key("approvedRemotes")) == endpoints.urls
    }

    func setRemote(_ url: String, approvedRemote: GitRemoteEndpoints) throws {
        guard syncState != .syncing else { throw JetError("Wait for the current sync to finish.") }
        try GitRepository.openOrCreate(at: root.path).setRemoteURL(url, approvedRemote: approvedRemote)
        defaults.set(approvedRemote.urls, forKey: key("approvedRemotes"))
        _ = try checkSyncSetup()
        syncState = .idle
    }

    public func refreshStatus() {
        let path = root.path
        Task.detached(priority: .utility) {
            let count = GitRepository.isRepository(at: path) ? ((try? GitRepository.open(at: path))?.changeCount() ?? 0) : 0
            await MainActor.run { self.pendingChanges = count }
        }
    }

    public func sync(author: GitAuthor, userInitiated: Bool = false) async {
        guard syncState != .syncing else { return }
        let approvedRemote: GitRemoteEndpoints?
        do { approvedRemote = try checkSyncSetup() } catch { return }
        flushEditors()
        syncState = .syncing

        let path = root.path
        let token = token
        let credentials = token.isEmpty ? nil : GitCredentials(username: username.isEmpty ? "git" : username, password: token)
        let device = AppModel.deviceName
        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try SyncEngine.sync(vaultPath: path, credentials: credentials, author: author, deviceName: device,
                                    approvedRemote: approvedRemote, userInitiated: userInitiated)
            }.value
            lastSync = Date()
            lastSyncSummary = report.summary
            syncPaused = false
            needsRetry = false
            transientFailures = 0
            // An update that was cut short has now finished: its banner no longer applies.
            if syncNotice == SyncInterrupted.notice || (pauseBanner != nil && syncNotice == pauseBanner) { syncNotice = nil }
            pauseBanner = nil
            if let notice = report.notice { syncNotice = notice }
            if !report.conflicts.isEmpty {
                lastConflictPaths = Array(Set(report.conflicts)).sorted()
                defaults.set(lastConflictPaths, forKey: key("lastConflicts"))
            }
            syncState = .idle
            if report.workingTreeChanged {
                refreshTree()
                contentVersion += 1
            }
        } catch {
            syncPaused = error is SyncPaused
            if error is SyncPaused {
                needsRetry = false
                transientFailures = 0
                // The retrying is over: say why, instead of promising that sync will finish by itself.
                if syncNotice == SyncInterrupted.notice {
                    syncNotice = error.localizedDescription
                    pauseBanner = syncNotice
                }
            } else if error is SyncInterrupted || error is SyncRetry {
                needsRetry = true
                transientFailures += 1
                retryAfter = Date().addingTimeInterval(Self.retryDelay(afterFailures: transientFailures))
            } else {
                // An ordinary failure (network, sign-in) has its own pace; an old retry deadline must not drive it.
                needsRetry = false
                if hasUnfinishedUpdate {
                    transientFailures += 1
                    retryAfter = Date().addingTimeInterval(Self.retryDelay(afterFailures: transientFailures))
                } else {
                    transientFailures = 0
                }
            }
            if error is SyncInterrupted {
                // Some files were written: show them, and tell the person it will finish by itself.
                syncNotice = SyncInterrupted.notice
                refreshTree()
                contentVersion += 1
            }
            syncState = .failed(error.localizedDescription)
        }
        refreshStatus()
    }

    /// Seconds to wait before retrying a failure that may clear up: 20, 40, 80, then every 120.
    static func retryDelay(afterFailures count: Int) -> TimeInterval {
        min(120, 20 * pow(2, Double(max(count, 1) - 1)))
    }

    /// An update that was cut short is still recorded in the vault (also true after the app was restarted).
    private var hasUnfinishedUpdate: Bool {
        var info = stat()
        return lstat(root.appendingPathComponent(".git/jet-pending-update").path, &info) == 0
    }

    /// Whether the loop should sync now. An unfinished update or a transient failure retries on its own
    /// (with a growing wait), whether or not any note changed; a pause waits for the person.
    func autoSyncDue(now: Date = Date()) -> Bool {
        guard autoSync, hasRemote, syncSetupError == nil, syncState != .syncing else { return false }
        let editsSettled = now.timeIntervalSince(lastLocalWrite) > 45
        // The periodic pull waits for a pause in writing (up to 15 minutes): a sync scans and commits the
        // vault and can reload the open note, which is no time to compete with the Pencil.
        let writing = now.timeIntervalSince(lastLocalWrite) < 10
        let stale = lastSync.map { now.timeIntervalSince($0) > (writing ? 900 : 300) } ?? true
        // While a recovery or a transient retry is waiting, its deadline decides everything: settled edits or
        // an old last sync must not start network and sign-in attempts before it.
        if !syncPaused, needsRetry || hasUnfinishedUpdate { return now >= retryAfter }
        return (pendingChanges > 0 && editsSettled && !syncPaused) || (stale && syncState == .idle)
    }

    /// Runs for as long as the vault is on screen: syncs on open, after edits settle, and periodically to pull.
    public func autoSyncLoop(author: @escaping @MainActor () -> GitAuthor) async {
        if hasRemote, autoSync { await sync(author: author()) }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { break }
            if autoSyncDue() { await sync(author: author()) }
        }
    }
}
