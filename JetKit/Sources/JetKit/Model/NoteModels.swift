import Foundation
import Observation
import PencilKit

/// The file was moved or deleted after the note was opened: saving would recreate it, so it refuses.
struct NoteGone: LocalizedError {
    var errorDescription: String? { "This note was moved or deleted, so Jet did not recreate it." }
}

enum NoteFile {
    static func read(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// Writes `data` next to `url` as `"<name> (<suffix>[ n]).<ext>"`, never overwriting anything.
    @discardableResult
    static func writeSibling(_ data: Data, beside url: URL, suffix stamp: String) throws -> URL {
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var number = 1
        while true {
            let suffix = stamp + (number == 1 ? "" : " \(number)")
            let name = "\(base) (\(suffix))" + (ext.isEmpty ? "" : ".\(ext)")
            let copy = url.deletingLastPathComponent().appendingPathComponent(name)
            do {
                try data.write(to: copy, options: .withoutOverwriting)
                return copy
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }

    /// The one way a note is written. Under the vault lock: nothing is written when the file already holds
    /// `data`; a file that was moved or deleted since `base` is never recreated (`NoteGone`) unless
    /// `allowCreate`; a file changed since `base` is first kept as a conflict copy. Returns whether it wrote.
    static func commit(_ data: Data, at url: URL, base: FileBase, lock: NSLock, allowCreate: Bool) throws -> Bool {
        try lock.withLock {
            let disk = try read(url)
            guard disk != data else { return false }
            if let disk {
                if FileBase.of(disk) != base { try writeSibling(disk, beside: url, suffix: SyncEngine.conflictSuffix()) }
            } else if base != .absent, !allowCreate {
                throw NoteGone()
            }
            try data.write(to: url, options: .atomic)
            return true
        }
    }
}

/// How a save ended: the edit is on disk, in a durable recovery record, or only in memory.
public enum SaveOutcome: Int, Comparable, Sendable {
    case clean, protected, unprotected

    public static func < (lhs: SaveOutcome, rhs: SaveOutcome) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Why the last save failed, and whether the edit is safely backed up.
public struct SaveProblem: Equatable, Sendable {
    public let message: String
    /// The note was moved or deleted (as opposed to a write that failed).
    public let isGone: Bool
    /// The edit is in a recovery record. False: it is only in memory.
    public let backedUp: Bool

    /// What a clean editor shows when its note was moved or deleted.
    /// Nothing is backed up because there is nothing unsaved.
    static let missing = SaveProblem(message: "This note was moved or deleted. No unsaved changes.",
                                     isGone: true, backedUp: false)
}

/// An unsaved edit that moves between editors: its bytes, the file it was written against, and the
/// recovery record that already protects it (if any).
public struct PendingEdit: Equatable, Sendable {
    public var content: Data
    public var base: FileBase
    public var recordID: UUID?
    public var relativePath: String
    public var created: Date?

    public init(content: Data, base: FileBase, recordID: UUID? = nil, relativePath: String = "", created: Date? = nil) {
        self.content = content
        self.base = base
        self.recordID = recordID
        self.relativePath = relativePath
        self.created = created
    }
}

/// What the vault session needs from an open note editor.
@MainActor
public protocol NoteEditor: AnyObject {
    var url: URL { get }
    /// The note's path inside its vault.
    var relativePath: String { get }
    var recordID: UUID? { get }
    var problem: SaveProblem? { get }
    var recoveryOffers: [RecoveryOffer] { get }
    var recoveryOffer: RecoveryOffer? { get }
    var recoveryOfferCount: Int { get }
    /// Whether there is an unsaved edit. Cheap: unlike `pendingEdit` it serializes nothing.
    var hasUnsavedChanges: Bool { get }
    /// The unsaved edit, if there is one.
    var pendingEdit: PendingEdit? { get }
    /// The bytes the note would be saved as now (for Save a Copy).
    var copyData: Data? { get }
    @discardableResult func saveNow(allowCreate: Bool) -> SaveOutcome
    /// True when the editor took the edit over; false leaves the edit with its caller.
    @discardableResult func adopt(_ edit: PendingEdit) -> Bool
    func checkForRecovery(excluding claimed: Set<UUID>)
    /// Stops this editor for good (its note was deleted or moved). Never touches recovery records.
    func detach()
    func discardChanges()
    /// Acts on the offer with id `offer` (the first one when nil), and only on it.
    func restoreRecovery(offer: UUID?, claimed: Set<UUID>)
    func discardRecovery(offer: UUID?, claimed: Set<UUID>)
}

extension NoteEditor {
    /// After Save a Copy exported `exported`: throws the unsaved edit away only when the note still holds
    /// exactly that content, so anything typed while the save panel was open is kept. Returns whether it did.
    @discardableResult
    public func discardChanges(ifStill exported: Data) -> Bool {
        guard copyData == exported else { return false }
        discardChanges()
        return true
    }
}

/// Everything the two note models share about keeping a file safe: where it lives, the file state the
/// edit started from, and the recovery record that protects the edit when a save fails.
@MainActor
final class NoteStorage {
    let url: URL
    let location: NoteLocation
    /// What the file held when this editor last loaded or saved it.
    var base: FileBase = .absent
    /// Those bytes (nil when it was missing), so a discard can show them even if the file is now gone.
    var baseData: Data?
    var recordID: UUID? { didSet { if oldValue != recordID { onClaimChange?() } } }
    /// Called when the record this note holds changes, so views showing other windows' offers refresh.
    var onClaimChange: (() -> Void)?
    var recordCreated: Date?

    init(url: URL, location: NoteLocation?) {
        self.url = url
        self.location = location ?? .standalone(url)
    }

    func setBase(_ data: Data?) {
        base = .of(data)
        baseData = data
    }

    /// Whether a sync holds the vault right now (committing or merging): a save would wait for it to finish.
    var vaultIsBusy: Bool {
        let lock = VaultIO.forVault(path: location.root.path).lock
        guard lock.try() else { return true }
        lock.unlock()
        return false
    }

    /// Waits, without holding up the main thread, until no sync holds the vault. False when cancelled.
    func waitForVault() async -> Bool {
        while vaultIsBusy {
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return false }
        }
        return true
    }

    struct Result {
        let outcome: SaveOutcome
        let problem: SaveProblem?
        let wrote: Bool
    }

    func commit(_ data: Data, allowCreate: Bool) -> Result {
        do {
            let wrote = try NoteFile.commit(data, at: url, base: base,
                                            lock: VaultIO.forVault(path: location.root.path).lock, allowCreate: allowCreate)
            setBase(data)
            removeOwnRecord()
            return Result(outcome: .clean, problem: nil, wrote: wrote)
        } catch {
            let id = recordID ?? UUID()
            recordID = id
            let created = recordCreated ?? Date()
            recordCreated = created
            let message = error.localizedDescription
            let record = RecoveryRecord(id: id, vaultID: location.vaultID, relativePath: location.relativePath,
                                        base: base, content: data, reason: message, created: created)
            do {
                try NoteRecovery.store(record)
                return Result(outcome: .protected, problem: SaveProblem(message: message, isGone: error is NoteGone, backedUp: true),
                              wrote: false)
            } catch let storeError {
                let full = "\(message) \(storeError.localizedDescription)"
                return Result(outcome: .unprotected, problem: SaveProblem(message: full, isGone: error is NoteGone, backedUp: false),
                              wrote: false)
            }
        }
    }

    func removeOwnRecord() {
        if let id = recordID { NoteRecovery.remove(id: id, vaultID: location.vaultID) }
        recordID = nil
        recordCreated = nil
    }

    /// Records for this note that are not claimed, newest first. Ones equal to what is on disk are deleted.
    func unclaimedOffers(excluding claimed: Set<UUID>) -> [RecoveryOffer] {
        let disk = try? NoteFile.read(url)
        var offers: [RecoveryOffer] = []
        for record in NoteRecovery.records(vaultID: location.vaultID)
        where isThisNote(record.relativePath) && record.id != recordID && !claimed.contains(record.id) {
            if let disk, record.content == disk {
                NoteRecovery.remove(id: record.id, vaultID: location.vaultID)
            } else {
                offers.append(RecoveryOffer(id: record.id, date: record.updated))
            }
        }
        return offers
    }

    /// Whether a record written for `path` belongs to this note. Exact match, or (when the note was renamed
    /// only in letter case on a case-insensitive volume, `Note.md` to `note.md`) the same file under a
    /// spelling that differs only by case. Case-sensitive (or unknown) volumes keep exact matching, since
    /// there `Note.md` and `note.md` can be separate hard links to one inode.
    func isThisNote(_ path: String, caseInsensitiveVolume: ((URL) -> Bool)? = nil) -> Bool {
        if path == location.relativePath { return true }
        guard path.caseInsensitiveCompare(location.relativePath) == .orderedSame else { return false }
        let other = location.root.appendingPathComponent(path)
        // Both files must sit on a volume confirmed case-insensitive (a case-sensitive volume can be mounted
        // beneath the vault), and on the same one. Unknown keeps exact matching.
        let check = caseInsensitiveVolume ?? Self.isConfirmedCaseInsensitive
        guard check(url), check(other), Self.sameVolume(url, other) else { return false }
        var mine = stat(), theirs = stat()
        guard lstat(url.path, &mine) == 0, lstat(other.path, &theirs) == 0 else { return false }
        return mine.st_dev == theirs.st_dev && mine.st_ino == theirs.st_ino
    }

    private static func isConfirmedCaseInsensitive(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames == false
    }

    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey]
        guard let x = try? a.resourceValues(forKeys: keys).volumeIdentifier as? NSObject,
              let y = try? b.resourceValues(forKeys: keys).volumeIdentifier as? NSObject else { return false }
        return x.isEqual(y)
    }

    func record(_ id: UUID) -> RecoveryRecord? { NoteRecovery.load(id: id, vaultID: location.vaultID) }

    func discardRecord(_ id: UUID) {
        NoteRecovery.remove(id: id, vaultID: location.vaultID)
        onClaimChange?()
    }
}

/// What a finger or the Pencil does on a handwritten page, besides writing with the picked tool.
public enum InkMode: Equatable, Sendable {
    /// Write, erase, etc. with the tool chosen in the tool picker.
    case draw
    /// Lasso-select strokes, then drag, copy or delete them.
    case lasso
    /// Drag down from a point to push everything below it down (or up to close a gap), like OneNote.
    case insertSpace
    /// Hand: one finger, the Pencil or a mouse drags the page around (scrolls it); nothing is drawn or changed.
    case pan
}

/// An open handwritten note. Saves are debounced; identical content is never rewritten,
/// so git only sees a change when a stroke actually changed.
@MainActor
@Observable
public final class InkNoteModel: NoteEditor {
    public let url: URL
    public private(set) var isReadOnly = false
    /// Whether the file on disk was made by a newer version of Jet than this one.
    public private(set) var isFromNewerVersion = false
    private var loadedPaper: PaperStyle = .lined
    public var paper: PaperStyle {
        get { loadedPaper }
        set {
            guard !refusesEdits, newValue != loadedPaper else { return }
            loadedPaper = newValue
            dirty = true
            saveNow()
        }
    }
    /// Bumped when the drawing was replaced from disk (first load, or after a sync).
    public var generation = 0
    public var showsToolPicker = true
    /// The canvas's current tool mode, for showing in the toolbar. The canvas owns it.
    public var mode: InkMode = .draw

    // The Mac's writing surface (mouse, trackpad or tablet). The toolbar sets these, the surface reads them.
    // Notes and PDFs open with the Hand, so a click or drag moves around instead of writing.
    public var surfaceTool: InkSurfaceTool = .hand
    public var penSwatch: InkSwatch = .black
    public var highlighterSwatch: InkSwatch = .yellow
    public var thickness: InkThickness = .medium
    /// Page zoom, in view points per page point (0 until the page first lays out). Not saved: it is how
    /// this window shows the page. Change it with `setZoom(_:)`, `zoomIn()`, `zoomOut()` or `zoomToFit()`.
    public internal(set) var zoom: CGFloat = 0
    /// The zoom at which the page's width just fills the view, as the view last laid it out.
    public internal(set) var fitZoom: CGFloat = 0
    /// Whether `zoom` was chosen with the whole page width in view. Then a narrower view zooms out to keep
    /// it in view, and a wider one goes back to `zoom`; otherwise the zoom stays and the page scrolls sideways.
    var zoomFitsWidth = true
    /// Whether there is something to undo or redo, for the toolbar. The canvas owns them.
    public var canUndo = false
    public var canRedo = false
    /// Bumped on every change to the strokes, so views that draw them know to redraw.
    public private(set) var revision = 0
    /// Changes whenever the page needs redrawing: its strokes changed, or it was reloaded from disk.
    public var renderVersion: Int { generation + revision }

    @ObservationIgnored public private(set) var drawing = PKDrawing()
    /// Pictures on the page. Observed, so the Mac's read-only view redraws when they change.
    public private(set) var images: [InkImage] = []
    /// The picture being dragged on the Mac, which the page leaves out so it isn't shown twice.
    var movingImageID: String?
    /// Typed text on the page (Add Text). Observed, so the page redraws when it changes.
    public private(set) var texts: [InkText] = []
    /// The text being typed in an editor right now, which the page leaves out so it isn't shown twice.
    public var editingTextID: String?
    /// True while Add Text is waiting for a place on the page or text is being typed, for the toolbar.
    public var isAddingText = false
    /// The text in an open editor as typed so far. It is saved with the note (a save or a sync while
    /// typing keeps it) but only becomes an undoable change when the editor closes. Set it through
    /// `updateTextDraft(_:)`, so each change also schedules a save.
    @ObservationIgnored public var textDraft: InkText?
    /// The bottom of the open text editor, in page points (nil when none is open). Observed, so the
    /// page grows to fit text typed near its end. Set by the canvas.
    public var textEditorBottom: CGFloat?
    @ObservationIgnored public var undo: () -> Void = {}
    /// Places a picture (a vault-relative path) in view on the page. Set by the canvas.
    @ObservationIgnored public var insertImage: (_ path: String, _ pixelSize: CGSize) -> Void = { _, _ in }
    /// Pastes the copied pictures onto the page. Set by the note's view, which saves them in the vault.
    @ObservationIgnored var pastePictures: () -> Void = {}
    @ObservationIgnored public var redo: () -> Void = {}
    /// Turns lasso or insert space on (or back off to the previous tool). Set by the canvas.
    @ObservationIgnored public var toggleTool: (InkMode) -> Void = { _ in }
    /// The Add Text command: lets the writer place a text box on the page and type in it. Set by the canvas.
    @ObservationIgnored public var beginAddingText: () -> Void = {}
    /// Told after each text change made through `addText`, `updateText`, `moveText` or `removeText`,
    /// with the texts as they were before, so the canvas can make it undoable and redraw.
    @ObservationIgnored public var textsEdited: (_ before: [InkText], _ actionName: String) -> Void = { _, _ in }
    /// Called after `addPicture` put a picture on the page, with the pictures before, so it can be undone.
    /// Set by the canvas.
    @ObservationIgnored var pictureAdded: (_ before: [InkImage]) -> Void = { _ in }
    /// Told, synchronously, when a reload from disk replaced the open editor's draft (see
    /// `reconcileTextDraft()`): with the new draft, or nil when the text was deleted on another device,
    /// so the editor shows it (or closes without putting it back) before anything else can save or close it.
    @ObservationIgnored public var textDraftReloaded: (_ draft: InkText?) -> Void = { _ in }
    @ObservationIgnored var drawingReloaded: () -> Void = {}
    @ObservationIgnored public var onWrite: () -> Void = {}

    @ObservationIgnored private let storage: NoteStorage
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored var isUsingCanvasTool = false
    @ObservationIgnored private var reloadDeferred = false
    /// Set once the note was deleted or moved away: nothing is saved or recovered after that.
    @ObservationIgnored private var detached = false
    /// Why the last save failed, until a save works or the changes are discarded. The edit stays in memory
    /// and is also kept in a recovery record outside the vault.
    private var saveProblem: SaveProblem?
    /// The file was moved or deleted while this editor was open (and had no unsaved edit).
    public private(set) var missingOnDisk = false
    /// Unsaved edits from earlier sessions that this note can restore, newest first.
    public private(set) var recoveryOffers: [RecoveryOffer] = []
    public var recoveryOffer: RecoveryOffer? { recoveryOffers.first }
    public var recoveryOfferCount: Int { recoveryOffers.count }
    public var hasUnsavedChanges: Bool { dirty }
    public var recordID: UUID? { _ = claimTick; return storage.recordID }
    private var claimTick = 0
    public var relativePath: String { storage.location.relativePath }
    private var refusesEdits: Bool { isReadOnly || missingOnDisk }
    public var isGone: Bool { missingOnDisk || saveProblem?.isGone == true }
    /// Whether typing and drawing reach this editor. A clean editor whose file is gone refuses edits, so the view must too.
    public var isEditable: Bool { !isReadOnly && !(isGone && !hasUnsavedChanges) }
    /// Whether an open canvas must re-derive its gestures and tools. Editability can change (the file went
    /// missing, or came back) without the drawing being replaced, so this cannot wait for a new `generation`.
    public static func canvasNeedsEditStateRefresh(appliedEditable: Bool?, editable: Bool) -> Bool {
        appliedEditable != editable
    }
    /// Whether the canvas must close its open text editor without committing: it lost editability (the note
    /// went missing) while text was being typed, and the model refuses further drafts, so the editor would
    /// otherwise keep taking keystrokes that go nowhere.
    public static func canvasShouldCloseTextEditor(editable: Bool, editorOpen: Bool) -> Bool {
        editorOpen && !editable
    }
    public var problem: SaveProblem? { saveProblem ?? (missingOnDisk ? .missing : nil) }

    /// Opens the note. Reads only the file: it registers nothing and picks up no earlier edits
    /// (the view calls `checkForRecovery(excluding:)` once it appears).
    public init(url: URL, location: NoteLocation? = nil) {
        self.url = url
        storage = NoteStorage(url: url, location: location)
        storage.onClaimChange = { [weak self] in self?.claimTick &+= 1 }
        reloadFromDisk(force: true)
    }

    /// Throws away the unsaved edit (and its recovery record) and shows what is on disk.
    public func discardChanges() {
        saveTask?.cancel()
        dirty = false
        saveProblem = nil
        storage.removeOwnRecord()
        reloadFromDisk(force: true)
    }

    public func detach() {
        detached = true
        saveTask?.cancel()
        dirty = false
        saveProblem = nil
        recoveryOffers = []
        storage.recordID = nil
    }

    public var pendingEdit: PendingEdit? {
        guard dirty, !detached, let data = snapshot() else { return nil }
        return PendingEdit(content: data, base: storage.base, recordID: storage.recordID,
                           relativePath: storage.location.relativePath, created: storage.recordCreated)
    }

    public var copyData: Data? { snapshot() }

    /// Takes over an unsaved edit from another editor (a closed window, or a recovery record) as this
    /// editor's own unsaved change.
    @discardableResult
    public func adopt(_ edit: PendingEdit) -> Bool {
        guard !detached, !isReadOnly, apply(edit.content) else { return false }
        storage.base = edit.base
        storage.recordID = edit.recordID
        storage.recordCreated = edit.created
        scheduleSave()
        return true
    }

    /// The content as a document this version can show and write back whole: strict decoding refuses a
    /// newer format or skipped elements, and the drawing must decode. Saving anything else would drop fields.
    private static func restorable(_ content: Data) -> (document: InkDocument, drawing: PKDrawing)? {
        guard let document = InkDocument.decode(content), let drawing = document.decodedDrawing else { return nil }
        return (document, drawing)
    }

    /// Loads recovered or adopted content into the page. False when it cannot be shown whole.
    private func apply(_ content: Data) -> Bool {
        guard let (document, restored) = Self.restorable(content) else { return false }
        loadedPaper = document.paper
        drawing = restored
        images = document.images ?? []
        texts = document.texts ?? []
        textDraft = nil
        generation += 1
        drawingReloaded()
        return true
    }

    /// Looks for unsaved content kept by earlier failed saves and offers it. Called by the view
    /// after it appears; it never changes the note by itself.
    public func checkForRecovery(excluding claimed: Set<UUID> = []) {
        guard !detached, !isReadOnly, !dirty else { return }
        recoveryOffers = storage.unclaimedOffers(excluding: claimed)
    }

    /// Loads the offered record as an unsaved edit against the file state it was written from, and saves it
    /// at once: newer disk content goes to a conflict copy, and a missing file is not recreated.
    public func restoreRecovery(offer id: UUID? = nil, claimed: Set<UUID> = []) {
        guard let offer = id == nil ? recoveryOffer : recoveryOffers.first(where: { $0.id == id }),
              !detached, !isReadOnly else { return }
        // Another window took this record since it was offered: the offer is stale.
        guard !claimed.contains(offer.id) else { recoveryOffers.removeAll { $0.id == offer.id }; return }
        if dirty {
            guard saveProblem == nil, saveNow() == .clean else { return }
        }
        guard let record = storage.record(offer.id) else {
            recoveryOffers.removeAll { $0.id == offer.id }
            return
        }
        guard adopt(PendingEdit(content: record.content, base: record.base, recordID: record.id,
                                relativePath: record.relativePath, created: record.created)) else { return }
        recoveryOffers.removeAll { $0.id == offer.id }
        saveNow()
    }

    public func discardRecovery(offer id: UUID? = nil, claimed: Set<UUID> = []) {
        guard let offer = id == nil ? recoveryOffer : recoveryOffers.first(where: { $0.id == id }) else { return }
        // A record another window holds protects that window's draft; never delete it from here.
        if !claimed.contains(offer.id) { storage.discardRecord(offer.id) }
        recoveryOffers.removeAll { $0.id == offer.id }
    }

    private func reloadFromDisk(force: Bool = false) {
        let data: Data?
        do {
            data = try NoteFile.read(url)
        } catch {
            isReadOnly = true
            reconcileTextDraft()
            drawingReloaded()
            return
        }
        // A note that existed when this editor loaded it and is now missing is gone: edits are refused,
        // and the last saved page stays on screen. Rechecked on every reload, so a brief gap recovers.
        let gone = data == nil && storage.base != .absent
        missingOnDisk = gone
        if gone && !force {
            foldSavedTextDraft()
            return
        }
        let source = gone ? storage.baseData : data
        guard force || isReadOnly || FileBase.of(source) != storage.base else { return }
        let document = InkDocument.decodeRecoveringElements(source ?? Data())
        let loadedDrawing = document?.decodedDrawing
        isReadOnly = document?.skippedElements != false || document?.isNewerVersion == true || loadedDrawing == nil
        isFromNewerVersion = document?.isNewerVersion == true
        loadedPaper = document?.paper ?? .lined
        drawing = loadedDrawing ?? PKDrawing()
        images = document?.images ?? []
        texts = document?.texts ?? []
        if !gone { storage.setBase(data) }
        dirty = false
        generation += 1
        reconcileTextDraft()
        drawingReloaded()
    }

    /// The note went missing with nothing waiting to save, so an open text draft was already written.
    /// Edits are refused from now on, which would orphan the draft (the editor's close can't clear it)
    /// and let a later draft overwrite the saved wording; so it moves into `texts`, as saving would
    /// write it. Nothing is scheduled and the base and dirty state stay as they are.
    private func foldSavedTextDraft() {
        guard !dirty, textDraft != nil else { return }
        texts = textsForSaving
        textDraft = nil
        editingTextID = nil
        // Close the canvas's text editor now, without committing: if the file returns with other
        // wording before the canvas refreshes, a stale editor must not write its old text back.
        textDraftReloaded(nil)
    }

    /// After a reload, the file is the truth for the open editor's text too: a reload only happens
    /// when nothing is waiting to save, so the draft was written before the sync and the file holds it
    /// merged with the other device's changes (its rewording, moving or deleting of the same text).
    /// - on the page: the draft becomes that text, so closing the editor untouched changes nothing;
    /// - not on the page but blank (new text not typed in yet, never saved): it stays as it is;
    /// - not on the page otherwise: it was deleted on another device, so the draft is dropped.
    private func reconcileTextDraft() {
        guard let draft = textDraft else { return }
        let reloaded: InkText?
        if isReadOnly {
            reloaded = nil
        } else if let onPage = texts.first(where: { $0.id == draft.id }) {
            reloaded = onPage
        } else {
            reloaded = draft.isBlank ? draft : nil
        }
        // Set directly, not through `updateTextDraft`: the file already holds this, so nothing needs saving.
        textDraft = reloaded
        if reloaded == nil { editingTextID = nil }
        textDraftReloaded(reloaded)
    }

    public func drawingChanged(_ newDrawing: PKDrawing) {
        guard !refusesEdits, newDrawing != drawing else { return }
        drawing = newDrawing
        revision += 1
        scheduleSave()
    }

    public func imagesChanged(_ newImages: [InkImage]) {
        guard !refusesEdits, newImages != images else { return }
        images = newImages
        scheduleSave()
    }

    /// Replaces the page's typed text as is (undo and redo, live dragging). Blank entries are dropped.
    public func textsChanged(_ newTexts: [InkText]) {
        guard !refusesEdits else { return }
        let kept = newTexts.filter { !$0.isBlank }
        guard kept != texts else { return }
        texts = kept
        scheduleSave()
    }

    /// Adds typed text starting where the page was clicked or tapped (see `InkText.placement`).
    /// Returns nil, adding nothing, when the text is blank.
    @discardableResult
    public func addText(_ string: String, at point: CGPoint, id: String = UUID().uuidString) -> InkText? {
        guard !refusesEdits else { return nil }
        let placement = InkText.placement(at: point)
        let text = InkText(id: id, text: string, origin: placement.origin, width: placement.width)
        guard !text.isBlank else { return nil }
        commitTexts(texts + [text], name: "Add Text")
        return text
    }

    /// Changes the wording of a text; blank wording removes it.
    public func updateText(_ id: String, to string: String) {
        guard let index = texts.firstIndex(where: { $0.id == id }), texts[index].text != string else { return }
        var updated = texts
        if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated.remove(at: index)
            commitTexts(updated, name: "Delete Text")
        } else {
            updated[index].text = string
            commitTexts(updated, name: "Edit Text")
        }
    }

    /// Moves a text so its top-left corner is at `origin` (kept on the page). Moving it right narrows
    /// its wrap width to fit inside the right margin, so it rewraps; moving it left keeps its width.
    public func moveText(_ id: String, to origin: CGPoint) {
        guard let index = texts.firstIndex(where: { $0.id == id }) else { return }
        var updated = texts
        updated[index] = InkText.moved(updated[index], to: origin)
        guard updated != texts else { return }
        commitTexts(updated, name: "Move Text")
    }

    public func removeText(_ id: String) {
        guard texts.contains(where: { $0.id == id }) else { return }
        commitTexts(texts.filter { $0.id != id }, name: "Delete Text")
    }

    /// The typed text at a page point, the topmost when they overlap. Only its written lines count,
    /// not the empty rest of its wrap width, so writing beside short text still makes ink.
    public func text(at point: CGPoint) -> InkText? {
        texts.last { $0.contains(point) }
    }

    /// Sets the open editor's text as typed so far (nil when the editor closes). The draft is saved
    /// with the note after the usual pause, so what is being typed survives a crash or a sync.
    public func updateTextDraft(_ draft: InkText?) {
        guard !refusesEdits, draft != textDraft else { return }
        textDraft = draft
        // Also when it closes, so a draft saved earlier never outlives an editor that was emptied.
        scheduleSave()
    }

    private func commitTexts(_ newTexts: [InkText], name: String) {
        let before = texts
        textsChanged(newTexts)
        if texts != before { textsEdited(before, name) }
    }

    /// Adds a picture (a vault-relative path) centred on `point`, kept inside `bounds` (the page, or
    /// one PDF page), at about half its pixel size and never bigger than most of the page.
    public func addPicture(_ path: String, pixelSize: CGSize, at point: CGPoint, within bounds: CGRect) {
        let frame = Self.pictureFrame(pixelSize: pixelSize, at: point, within: bounds)
        let before = images
        imagesChanged(images + [InkImage(path: path, frame: frame)])
        if images != before { pictureAdded(before) }
    }

    public nonisolated static func pictureFrame(pixelSize: CGSize, at point: CGPoint, within bounds: CGRect,
                                                maxHeight: CGFloat = 600) -> CGRect {
        let natural = CGSize(width: max(pixelSize.width, 1) / 2, height: max(pixelSize.height, 1) / 2)
        let fit = min(1, 560 / natural.width, maxHeight / natural.height, (bounds.width - 80) / natural.width)
        var size = CGSize(width: max(natural.width * fit, 40), height: max(natural.height * fit, 40 * natural.height / natural.width))
        // Staying whole on a short page matters more than not being narrow.
        let shrink = min(1, max(bounds.height - 32, 1) / size.height)
        size = CGSize(width: size.width * shrink, height: size.height * shrink)
        var origin = CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2)
        origin.x = min(max(origin.x, bounds.minX + 16), max(bounds.minX + 16, bounds.maxX - 16 - size.width))
        origin.y = max(origin.y, bounds.minY + 16)
        if bounds.height.isFinite {
            origin.y = min(origin.y, max(bounds.minY + 16, bounds.maxY - 16 - size.height))
        }
        return CGRect(origin: origin, size: size)
    }

    private func scheduleSave() {
        guard !detached else { return }
        dirty = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            // A sync committing or merging holds the vault: wait for it here rather than freeze the page in saveNow.
            guard !Task.isCancelled, await self?.storage.waitForVault() == true else { return }
            self?.saveNow()
        }
    }

    /// The page's typed text with the editor's draft in it.
    private var textsForSaving: [InkText] {
        guard let draft = textDraft else { return texts }
        var result = texts
        if let index = result.firstIndex(where: { $0.id == draft.id }) { result[index] = draft } else { result.append(draft) }
        return result.filter { !$0.isBlank }
    }

    private func snapshot() -> Data? {
        let data = InkDocument(paper: paper, drawing: drawing.dataRepresentation(), images: images,
                               texts: textsForSaving).encoded()
        return data.isEmpty ? nil : data
    }

    /// Writes now and waits for it (closing the note, quitting, a drawing tool finishing, and the
    /// debounced autosave). A failed save keeps the edit in memory and in a recovery record outside the
    /// vault; the result says whether that record could be written.
    @discardableResult
    public func saveNow(allowCreate: Bool = false) -> SaveOutcome {
        saveTask?.cancel()
        guard !detached, !isReadOnly, dirty || (allowCreate && missingOnDisk), let data = snapshot() else { return .clean }
        if !missingOnDisk && FileBase.of(data) == storage.base { markClean(); return .clean }
        let result = storage.commit(data, allowCreate: allowCreate)
        saveProblem = result.problem
        if result.outcome == .clean {
            missingOnDisk = false
            dirty = false
            if result.wrote { onWrite() }
        }
        return result.outcome
    }

    private func markClean() {
        dirty = false
        saveProblem = nil
        storage.removeOwnRecord()
    }

    public func reloadIfChangedOnDisk() {
        guard !dirty else { return }
        if isUsingCanvasTool {
            reloadDeferred = true
            return
        }
        reloadFromDisk()
    }

    func finishUsingCanvasTool() {
        isUsingCanvasTool = false
        guard reloadDeferred else { return }
        reloadDeferred = false
        reloadIfChangedOnDisk()
    }
}

/// An open Markdown note.
@MainActor
@Observable
public final class MarkdownNoteModel: NoteEditor {
    public let url: URL
    public private(set) var isReadOnly = false
    private var loadedText = ""
    public var text: String {
        get { loadedText }
        set {
            guard !isReadOnly, !missingOnDisk, newValue != loadedText else { return }
            guard !detached else { return }
            loadedText = newValue
            scheduleSave()
        }
    }

    @ObservationIgnored public var onWrite: () -> Void = {}
    @ObservationIgnored private let storage: NoteStorage
    /// The text the file held when this editor last loaded or saved it (nil after adopting an edit).
    @ObservationIgnored private var baseText: String?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Set once the note was deleted or moved away: nothing is saved or recovered after that.
    @ObservationIgnored private var detached = false
    /// Why the last save failed, until a save works or the changes are discarded. The edit stays in memory
    /// and is also kept in a recovery record outside the vault.
    private var saveProblem: SaveProblem?
    /// The file was moved or deleted while this editor was open (and had no unsaved edit).
    public private(set) var missingOnDisk = false
    /// Unsaved edits from earlier sessions that this note can restore, newest first.
    public private(set) var recoveryOffers: [RecoveryOffer] = []
    public var recoveryOffer: RecoveryOffer? { recoveryOffers.first }
    public var recoveryOfferCount: Int { recoveryOffers.count }
    public var hasUnsavedChanges: Bool { dirty }
    public var recordID: UUID? { _ = claimTick; return storage.recordID }
    private var claimTick = 0
    public var relativePath: String { storage.location.relativePath }
    public var isGone: Bool { missingOnDisk || saveProblem?.isGone == true }
    /// Whether typing and drawing reach this editor. A clean editor whose file is gone refuses edits, so the view must too.
    public var isEditable: Bool { !isReadOnly && !(isGone && !hasUnsavedChanges) }
    public var problem: SaveProblem? { saveProblem ?? (missingOnDisk ? .missing : nil) }

    /// Opens the note. Reads only the file: it registers nothing and picks up no earlier edits
    /// (the view calls `checkForRecovery(excluding:)` once it appears).
    public init(url: URL, location: NoteLocation? = nil) {
        self.url = url
        storage = NoteStorage(url: url, location: location)
        storage.onClaimChange = { [weak self] in self?.claimTick &+= 1 }
        reloadFromDisk(force: true)
    }

    /// Throws away the unsaved edit (and its recovery record) and shows what is on disk.
    public func discardChanges() {
        saveTask?.cancel()
        dirty = false
        saveProblem = nil
        storage.removeOwnRecord()
        reloadFromDisk(force: true)
    }

    public func detach() {
        detached = true
        saveTask?.cancel()
        dirty = false
        saveProblem = nil
        recoveryOffers = []
        storage.recordID = nil
    }

    public var pendingEdit: PendingEdit? {
        guard dirty, !detached else { return nil }
        return PendingEdit(content: Data(text.utf8), base: storage.base, recordID: storage.recordID,
                           relativePath: storage.location.relativePath, created: storage.recordCreated)
    }

    public var copyData: Data? { Data(text.utf8) }

    /// Takes over an unsaved edit (from a closed window, or a recovery record) as this editor's own
    /// unsaved change, written against the file state the edit started from.
    @discardableResult
    public func adopt(_ edit: PendingEdit) -> Bool {
        guard !detached, !isReadOnly, let adopted = String(data: edit.content, encoding: .utf8) else { return false }
        loadedText = adopted
        baseText = nil
        storage.base = edit.base
        storage.recordID = edit.recordID
        storage.recordCreated = edit.created
        dirty = true
        scheduleSave()
        return true
    }

    /// Looks for unsaved content kept by earlier failed saves and offers it. Called by the view
    /// after it appears; it never changes the note by itself.
    public func checkForRecovery(excluding claimed: Set<UUID> = []) {
        guard !detached, !isReadOnly, !dirty else { return }
        recoveryOffers = storage.unclaimedOffers(excluding: claimed)
    }

    /// Loads the offered record as an unsaved edit against the file state it was written from, and saves it
    /// at once: newer disk content goes to a conflict copy, and a missing file is not recreated.
    public func restoreRecovery(offer id: UUID? = nil, claimed: Set<UUID> = []) {
        guard let offer = id == nil ? recoveryOffer : recoveryOffers.first(where: { $0.id == id }),
              !detached, !isReadOnly else { return }
        // Another window took this record since it was offered: the offer is stale.
        guard !claimed.contains(offer.id) else { recoveryOffers.removeAll { $0.id == offer.id }; return }
        if dirty {
            guard saveProblem == nil, saveNow() == .clean else { return }
        }
        guard let record = storage.record(offer.id) else {
            recoveryOffers.removeAll { $0.id == offer.id }
            return
        }
        guard String(data: record.content, encoding: .utf8) != nil else { return }
        recoveryOffers.removeAll { $0.id == offer.id }
        adopt(PendingEdit(content: record.content, base: record.base, recordID: record.id,
                          relativePath: record.relativePath, created: record.created))
        saveNow()
    }

    public func discardRecovery(offer id: UUID? = nil, claimed: Set<UUID> = []) {
        guard let offer = id == nil ? recoveryOffer : recoveryOffers.first(where: { $0.id == id }) else { return }
        // A record another window holds protects that window's draft; never delete it from here.
        if !claimed.contains(offer.id) { storage.discardRecord(offer.id) }
        recoveryOffers.removeAll { $0.id == offer.id }
    }

    private func scheduleSave() {
        dirty = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            // A sync committing or merging holds the vault: wait for it here rather than freeze typing in saveNow.
            guard !Task.isCancelled, await self?.storage.waitForVault() == true else { return }
            self?.saveNow()
        }
    }

    private func reloadFromDisk(force: Bool = false) {
        let data: Data?
        do {
            data = try NoteFile.read(url)
        } catch {
            isReadOnly = true
            return
        }
        // A note that existed when this editor loaded it and is now missing is gone: edits are refused,
        // and the last saved text stays on screen. Rechecked on every reload, so a brief gap recovers.
        let gone = data == nil && storage.base != .absent
        missingOnDisk = gone
        if gone && !force { return }
        let source = gone ? storage.baseData : data
        guard force || isReadOnly || FileBase.of(source) != storage.base else { return }
        let disk = Self.decodeText(source ?? Data())
        isReadOnly = disk == nil
        loadedText = disk ?? ""
        if !gone { storage.setBase(data) }
        baseText = loadedText
        dirty = false
    }

    private static func decodeText(_ data: Data) -> String? {
        // A BOM identifies UTF-16 even when the bytes would otherwise be valid in a legacy encoding.
        let hasUTF16BOM = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        if hasUTF16BOM && data.count % 2 != 0 { return nil }
        let encodings: [String.Encoding] = hasUTF16BOM ? [.utf16] : [.utf8, .windowsCP1252, .isoLatin1]
        for encoding in encodings {
            guard let text = String(data: data, encoding: encoding) else { continue }
            // Single-byte encodings can decode binary data. Reject it when it contains non-text controls.
            guard text.unicodeScalars.allSatisfy({ scalar in
                switch scalar.value {
                case 9...13: true
                case 0...31, 127...159: false
                default: true
                }
            }) else { continue }
            return text
        }
        return nil
    }

    /// Writes now and waits for it (closing the note, quitting, and the debounced autosave). A failed save
    /// keeps the edit in memory and in a recovery record outside the vault; the result says whether that
    /// record could be written.
    @discardableResult
    public func saveNow(allowCreate: Bool = false) -> SaveOutcome {
        saveTask?.cancel()
        guard !detached, !isReadOnly, dirty || (allowCreate && missingOnDisk) else { return .clean }
        let written = text, data = Data(written.utf8)
        if !missingOnDisk && (written == baseText || FileBase.of(data) == storage.base) { markClean(); return .clean }
        let result = storage.commit(data, allowCreate: allowCreate)
        saveProblem = result.problem
        if result.outcome == .clean {
            missingOnDisk = false
            baseText = written
            dirty = false
            if result.wrote { onWrite() }
        }
        return result.outcome
    }

    private func markClean() {
        dirty = false
        saveProblem = nil
        storage.removeOwnRecord()
    }

    public func reloadIfChangedOnDisk() {
        guard !dirty else { return }
        reloadFromDisk()
    }

    /// Flips the `- [ ]` checkbox on the given source line.
    public func toggleTask(atLine line: Int) {
        var lines = text.components(separatedBy: "\n")
        guard lines.indices.contains(line) else { return }
        if let range = lines[line].range(of: "[ ]") {
            lines[line].replaceSubrange(range, with: "[x]")
        } else if let range = lines[line].range(of: "[x]", options: .caseInsensitive) {
            lines[line].replaceSubrange(range, with: "[ ]")
        }
        text = lines.joined(separator: "\n")
    }
}

/// A tool that can sit in the iPad's tool picker, besides the lasso and Insert Space (always there).
public enum InkPickerTool: String, CaseIterable, Identifiable, Sendable {
    case pen, monoline, fountainPen, marker, pencil, watercolor, crayon, eraser, ruler

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .pen: "Pen"
        case .monoline: "Monoline"
        case .fountainPen: "Fountain pen"
        case .marker: "Highlighter"
        case .pencil: "Pencil"
        case .watercolor: "Watercolor"
        case .crayon: "Crayon"
        case .eraser: "Eraser"
        case .ruler: "Ruler"
        }
    }

    public var detail: String {
        switch self {
        case .pen: "Smooth ink that varies with pressure"
        case .monoline: "Even-width ink, like a ballpoint"
        case .fountainPen: "Ink that varies with the angle of the Pencil"
        case .marker: "See-through marker for highlighting"
        case .pencil: "Textured graphite; tilt to shade"
        case .watercolor: "Soft colour that blends"
        case .crayon: "Waxy, textured colour"
        case .eraser: "Erases whole strokes or pixels"
        case .ruler: "Draw straight lines along it"
        }
    }

    public var symbol: String {
        switch self {
        case .pen: "pencil.tip"
        case .monoline: "pencil.line"
        case .fountainPen: "pencil.and.scribble"
        case .marker: "highlighter"
        case .pencil: "pencil"
        case .watercolor: "paintbrush"
        case .crayon: "paintbrush.pointed"
        case .eraser: "eraser"
        case .ruler: "ruler"
        }
    }

    /// Whether this tool puts ink on the page (the picker needs at least one).
    public var inks: Bool { self != .eraser && self != .ruler }

    public static let defaults: [InkPickerTool] = [.pen, .monoline, .marker, .pencil, .eraser, .ruler]
    public static let storageKey = "jet.ink.tools"

    /// The tools in the picker, in order, from their stored form ("pen,marker,eraser").
    public static func decode(_ stored: String) -> [InkPickerTool] {
        var seen = Set<InkPickerTool>()
        let tools = stored.split(separator: ",").compactMap { InkPickerTool(rawValue: String($0)) }.filter { seen.insert($0).inserted }
        return tools.contains(where: \.inks) ? tools : defaults
    }

    public static func encode(_ tools: [InkPickerTool]) -> String {
        tools.map(\.rawValue).joined(separator: ",")
    }
}

/// How Jet opens a file, by its extension.
public enum FileKind: Sendable {
    case ink, markdown, text, pdf, image, other

    public nonisolated static let textExtensions: Set<String> = [
        "txt", "text", "csv", "tsv", "json", "yaml", "yml", "toml", "xml", "log", "ini", "cfg", "conf", "env",
        "sh", "zsh", "bash", "fish", "py", "js", "mjs", "ts", "tsx", "jsx", "swift", "c", "h", "cc", "cpp", "hpp",
        "m", "mm", "java", "kt", "kts", "go", "rs", "rb", "php", "css", "scss", "less", "sql", "tex", "bib",
        "org", "rst", "adoc", "lua", "r", "dart", "scala", "gradle", "properties", "srt", "vtt",
    ]

    public init(path: String) {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "ink": self = .ink
        case "md", "markdown": self = .markdown
        case "pdf": self = .pdf
        case _ where ImageFiles.extensions.contains(ext): self = .image
        case _ where Self.textExtensions.contains(ext): self = .text
        default: self = .other
        }
    }

    public var symbol: String {
        switch self {
        case .ink: "pencil.tip"
        case .markdown: "doc.text"
        case .text: "doc.plaintext"
        case .pdf: "doc.richtext"
        case .image: "photo"
        case .other: "doc"
        }
    }
}
