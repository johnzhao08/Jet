#if os(macOS)
import SwiftUI
import AppKit
import PencilKit

/// The Mac's writing surface for handwritten notes and PDFs.
///
/// - The page itself (paper, pictures, PDF pages, ink) is still drawn by `InkPagesView` and
///   `PDFPagesView`. This view is a transparent `NSView` laid over it that only takes the pointer:
///   a mouse, a trackpad (pressure on a Force Touch one) or a drawing tablet.
/// - Each press, drag and release becomes one `PKStroke` through `InkStrokeBuilder`, handed to the
///   `InkNoteModel` the way the iPad canvas hands over its drawing, so both save the same file.
/// - While the pointer is down the stroke is previewed here; once it is saved the page redraws it.
/// - Scroll wheel and trackpad scrolling are not handled here, so they reach the page's scroll view.
/// - The Hand tool, or a drag with the right mouse button whatever the tool, moves the page around by
///   scrolling that same scroll view, so zoom and scroll limits stay its own and nothing on the page
///   changes. A right-click that doesn't move still opens the context menu.
/// - Paste puts a copied picture in the middle of what's on screen, as on iPad;
///   Paste Picture in the right-click menu puts it where the page was clicked (see `pastePictures`).
/// - A picture just pasted or dropped is selected, and so is one clicked with the Hand, or chosen with
///   Move or Resize Picture in its right-click menu whatever the tool. A drag then moves it, or resizes it
///   by a corner, and Delete takes it off, until a click elsewhere or Escape lets go. Otherwise tools write over pictures as usual.
/// - With the Add Text tool, a click opens a text editor (an `NSTextView`) on the page at that spot,
///   or on the typed text clicked; dragging typed text moves it. Right-clicking typed text with any
///   tool offers Edit Text and Delete Text. The page draws committed text; the editor shows the text
///   being typed, laid out the same way (`InkTextLayout`).
struct InkSurface: NSViewRepresentable {
    let model: InkNoteModel
    /// View points per page point.
    let scale: CGFloat
    /// The page point under this view's top-left corner.
    let origin: CGPoint
    let tool: InkSurfaceTool
    let swatch: InkSwatch
    let thickness: InkThickness
    let dark: Bool
    /// Changes when the note was reloaded from disk, which ends the undo history.
    let generation: Int
    /// Whether the note accepts edits; losing it closes an open text editor.
    let editable: Bool
    let pdfPages: PDFPages?
    let findRect: CGRect?
    let findRequest: Int
    let closeFind: (() -> Void)?
    let paste: PicturePasteTarget?

    /// Reads the toolbar's choices from the model, so the page redraws the surface when they change.
    init(writer model: InkNoteModel, scale: CGFloat, origin: CGPoint, dark: Bool, pdfPages: PDFPages? = nil,
         findRect: CGRect? = nil, findRequest: Int = 0, closeFind: (() -> Void)? = nil,
         paste: PicturePasteTarget? = nil) {
        self.paste = paste
        self.model = model
        self.scale = scale
        self.origin = origin
        self.dark = dark
        self.pdfPages = pdfPages
        self.findRect = findRect
        self.findRequest = findRequest
        self.closeFind = closeFind
        tool = model.surfaceTool
        swatch = model.surfaceTool == .highlighter ? model.highlighterSwatch : model.penSwatch
        thickness = model.thickness
        generation = model.generation
        editable = model.isEditable
    }

    func makeNSView(context: Context) -> InkSurfaceView {
        let view = InkSurfaceView(model: model, pdfPages: pdfPages)
        model.undo = { [weak view] in view?.undoLast() }
        model.redo = { [weak view] in view?.redoLast() }
        model.textsEdited = { [weak view, weak model] before, name in
            guard let view, let model else { return }
            view.recordTexts(from: before, to: model.texts, name: name)
        }
        model.pictureAdded = { [weak view] before in view?.picturesAdded(before: before, name: "Insert Picture") }
        model.beginAddingText = { [weak model] in model?.surfaceTool = .text }
        return view
    }

    func updateNSView(_ view: InkSurfaceView, context: Context) {
        view.configure(scale: scale, origin: origin, tool: tool, swatch: swatch, thickness: thickness,
                       dark: dark, generation: generation, editable: editable)
        view.pasteTarget = paste
        view.updateFindClose(closeFind)
        view.revealFindRect(findRect, request: findRequest)
    }
}

final class InkSurfaceView: NSView, NSTextViewDelegate, NSUserInterfaceValidations {
    /// Where pasted pictures go (nil: nothing can be pasted).
    var pasteTarget: PicturePasteTarget?
    /// True while pasted pictures are being placed: together they are one undoable change.
    private var isPlacingPaste = false
    /// The latest paste, which the next one waits for so they land in the order they were made.
    private var lastPaste: Task<Void, Never>?
    /// True once the page was closed, so a paste still being readied is dropped.
    private var isClosed = false
    private let model: InkNoteModel
    private let history = UndoManager()
    private var observers: [NSObjectProtocol] = []

    private var scale: CGFloat = 1
    private var origin: CGPoint = .zero
    private var tool: InkSurfaceTool = .pen
    private var swatch: InkSwatch = .black
    private var thickness: InkThickness = .medium
    private var dark = false
    private var generation: Int?
    private var strokeGeneration: Int?

    /// The stroke being written: the pointer readings so far, in page points, and what it is written with.
    private var samples: [InkSample] = []
    private var activeTool: InkSurfaceTool?
    /// The inking tool of the stroke on screen, which outlives the press until the page has drawn it.
    private var previewTool: InkSurfaceTool?
    private var activeSwatch: InkSwatch = .black
    private var activeThickness: InkThickness = .medium
    /// The page before this press, to undo back to.
    private var drawingBefore: PKDrawing?
    private var lastEraserPoint: CGPoint = .zero
    /// True while a tablet's eraser end is near the surface.
    private var tabletEraser = false
    private var pointerMonitor: Any?
    private let pdfLinks: PDFLinks?
    private var findRect: CGRect?
    private var findRequest = 0
    private var closeFind: (() -> Void)?
    private weak var observedPDFClip: NSClipView?
    /// Bumped to cancel a pending clean-up of the preview.
    private var previewToken = 0

    /// The open text editor and the text it edits (its id is made up front for new text).
    private var textEditor: NSTextView?
    private var editingText: InkText?
    /// Typing's own undo history, separate from the page's: the whole edit becomes one page undo when it closes.
    private let editorUndo = UndoManager()
    /// Typed text being pressed on with Add Text: the text, where the press began, the page's texts
    /// then, and whether it has been dragged (a press without a drag edits it instead).
    private var textDrag: (text: InkText, start: CGPoint, before: [InkText], moved: Bool)?
    /// A drag moving the page around: where it began (window coordinates) and the page's scroll
    /// position then (its clip view's bounds origin).
    private var pan: (start: NSPoint, origin: NSPoint)?
    private var pressedLink: PDFLink?

    /// The picture that a drag moves or resizes (it may since have left the page, see `selectedImage`).
    private var selectedImageID: String?
    private let selectionView = PictureSelectionView(frame: .zero)
    /// A press on the selected picture: its corner (nil: inside it), where it began on the page and in the
    /// window, the picture's frame then and now, and whether it has been dragged.
    private var pictureDrag: (corner: PictureCorner?, start: CGPoint, press: NSPoint, before: CGRect, frame: CGRect, moved: Bool)?
    /// Bumped to cancel a pending clean-up of the dragged picture.
    private var pictureToken = 0
    /// Where a press let go of the selected picture with a pen in hand: only a drag from there writes.
    private var releasingPress: NSPoint?

    private enum GestureOwner {
        case primary
        case secondary(NSEvent)
    }

    private var gestureOwner: GestureOwner?

    init(model: InkNoteModel, pdfPages: PDFPages? = nil) {
        self.model = model
        pdfLinks = pdfPages.flatMap { pages in
            pages.url == nil ? nil : PDFLinks(pages: pages)
        }
        super.init(frame: .zero)
        pdfLinks?.didLoadPage = { [weak self] in
            guard let self else { return }
            self.refreshCursor()
            #if DEBUG
            NSAccessibility.post(element: self, notification: .valueChanged)
            #endif
        }
        layerContentsRedrawPolicy = .duringViewResize
        model.textDraftReloaded = { [weak self] draft in self?.textDraftReloaded(draft) }
        history.groupsByEvent = false
        history.levelsOfUndo = 200
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: history, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshUndoState() }
            })
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("ink-surface")
        setAccessibilityLabel("Handwriting")
        selectionView.isHidden = true
        addSubview(selectionView)
        setAccessibilityHelp("Press and drag with a mouse, trackpad or pen to write on the page.")
    }

    override func accessibilityValue() -> Any? {
        let count = model.drawing.strokes.count
        var value = count == 1 ? "1 stroke" : "\(count) strokes"
        let texts = model.texts.count
        if texts > 0 { value += texts == 1 ? ", 1 text box" : ", \(texts) text boxes" }
        if selectedImage != nil { value += ", picture selected" }
        #if DEBUG
        if let pdfLinks {
            if pdfLinks.pages.url != nil, window?.firstResponder === self { value += ", keyboard focused" }
            let page = pdfLinks.pages.firstPage(endingAfter: origin.y + visibleRect.minY / scale)
            if pdfLinks.isPageLoaded(page) { value += ", links ready for page \(page + 1)" }
        }
        #endif
        return value
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        scrollObserver.map { NotificationCenter.default.removeObserver($0.token) }
    }

    // MARK: Configuration

    func configure(scale: CGFloat, origin: CGPoint, tool: InkSurfaceTool, swatch: InkSwatch,
                   thickness: InkThickness, dark: Bool, generation: Int, editable: Bool = true) {
        let scale = max(scale, 0.01)
        if !samples.isEmpty, scale != self.scale || origin != self.origin || dark != self.dark {
            needsDisplay = true
        }
        let toolChanged = tool != self.tool
        // A zoom that didn't come from a trackpad pinch (the zoom menu, Zoom In and Out, a window resize)
        // keeps the page point at the middle of the view in the middle.
        if scale != self.scale, window != nil, let clip = enclosingScrollView?.contentView {
            let middle = CGPoint(x: clip.bounds.midX, y: clip.bounds.midY)
            anchorZoom(.centre, to: scale, page: pagePoint(at: convert(middle, from: clip)),
                       viewport: CGPoint(x: clip.bounds.width / 2, y: clip.bounds.height / 2))
        }
        self.scale = scale
        self.origin = origin
        defer { applyZoomAnchor() }
        self.tool = tool
        self.swatch = swatch
        self.thickness = thickness
        self.dark = dark
        reconcileGeneration(generation)
        if InkNoteModel.canvasShouldCloseTextEditor(editable: editable, editorOpen: textEditor != nil) {
            endTextEditing(commit: false)
        }
        if toolChanged {
            if tool != .text { endTextEditing() }
        }
        if toolChanged || !editable { selectImage(nil) }
        updatePDFPrefetch()
        if toolChanged { refreshCursor() }
        layoutTextEditor()
        layoutSelection()
    }

    private func reconcileGeneration(_ generation: Int) {
        if let previous = self.generation, previous != generation {
            // The note was replaced from disk (a sync), so what the history undoes no longer exists.
            history.removeAllActions()
            refreshUndoState()
            // A text drag under way would put back the texts from before the sync when dropped.
            textDrag = nil
            cancelPictureDrag()
        }
        self.generation = generation
    }

    // MARK: Undo and redo

    override var undoManager: UndoManager? { history }

    func undoLast() {
        reconcileGeneration(model.generation)
        endTextEditing()
        cancelPictureDrag()
        if history.canUndo { history.undo() }
    }

    func redoLast() {
        reconcileGeneration(model.generation)
        endTextEditing()
        cancelPictureDrag()
        if history.canRedo { history.redo() }
    }

    private func refreshUndoState() {
        if model.canUndo != history.canUndo { model.canUndo = history.canUndo }
        if model.canRedo != history.canRedo { model.canRedo = history.canRedo }
    }

    /// Makes `new` the page and remembers `old` so it can be undone.
    private func record(from old: PKDrawing, to new: PKDrawing, name: String) {
        history.beginUndoGrouping()
        history.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restore(old, then: new, name: name) }
        }
        history.setActionName(name)
        history.endUndoGrouping()
    }

    /// Puts `drawing` on the page, registering the way back to `other` (this is both undo and redo).
    private func restore(_ drawing: PKDrawing, then other: PKDrawing, name: String) {
        model.drawingChanged(drawing)
        // An erase still under way counts from here on, or it would record this undo as its own change.
        if drawingBefore != nil { drawingBefore = model.drawing }
        history.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restore(other, then: drawing, name: name) }
        }
        history.setActionName(name)
    }

    /// Registers a change to the typed text (made through the model) so it can be undone.
    func recordTexts(from old: [InkText], to new: [InkText], name: String) {
        history.beginUndoGrouping()
        history.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restoreTexts(old, then: new, name: name) }
        }
        history.setActionName(name)
        history.endUndoGrouping()
    }

    private func restoreTexts(_ texts: [InkText], then other: [InkText], name: String) {
        model.textsChanged(texts)
        textDrag = nil  // or a drag still under way would put back the texts from before this
        history.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restoreTexts(other, then: texts, name: name) }
        }
        history.setActionName(name)
    }

    /// Registers a change to the page's pictures so it can be undone.
    private func recordImages(from old: [InkImage], to new: [InkImage], name: String) {
        history.beginUndoGrouping()
        history.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restoreImages(old, then: new, name: name) }
        }
        history.setActionName(name)
        history.endUndoGrouping()
    }

    private func restoreImages(_ images: [InkImage], then other: [InkImage], name: String) {
        model.imagesChanged(images)
        layoutSelection()
        refreshCursor()
        history.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restoreImages(other, then: images, name: name) }
        }
        history.setActionName(name)
    }

    // MARK: Pasting pictures

    private func canPaste(from pasteboard: NSPasteboard = .general) -> Bool {
        model.isEditable && pasteTarget != nil && PicturePaste.carriesPicture(pasteboard)
    }

    /// Puts the copied pictures on the page around `point` (page points), as one undoable change, once they
    /// are readied (nil: there is nothing to paste). Without a point they go in the middle of what's on screen.
    @discardableResult
    func pastePictures(from pasteboard: NSPasteboard = .general, at point: CGPoint? = nil) -> Task<Void, Never>? {
        guard canPaste(from: pasteboard), let pasteTarget else { return nil }
        let point = point ?? pagePoint(at: CGPoint(x: visibleRect.midX, y: visibleRect.midY))
        let copied = PicturePaste.copied(on: pasteboard)
        let earlier = lastPaste
        let paste = Task { [weak self] in
            let pictures = await PicturePaste.prepare(copied)
            await earlier?.value
            self?.place(pictures, of: copied.count, around: point, in: pasteTarget)
        }
        lastPaste = paste
        return paste
    }

    /// Beeps when some of the `copied` pictures couldn't be read or kept.
    private func place(_ pictures: [PicturePaste.Ready], of copied: Int, around point: CGPoint, in target: PicturePasteTarget) {
        guard !isClosed, model.isEditable else { return }
        var point = point
        let before = model.images
        isPlacingPaste = true
        for picture in pictures {
            guard let path = target.session.addImage(picture.data, type: picture.type, named: picture.name) else { continue }
            let pixels = ImageFiles.pixelSize(of: target.session.url(for: path)) ?? CGSize(width: 800, height: 600)
            target.place(path, pixels, point, target.bounds(point))
            point.x += 24
            point.y += 24
        }
        isPlacingPaste = false
        if model.images != before { picturesAdded(before: before, name: "Paste Picture") }
        if model.images.count - before.count < copied { NSSound.beep() }
    }

    /// Pictures were pasted or dropped (`before`: the page's pictures without them), so that can be undone.
    /// Unless text is being typed on the page, the last one is selected to be put in place. The page takes
    /// focus, which may still be in the sidebar, so that Undo and Escape reach it, but not from other typing (Find).
    func picturesAdded(before: [InkImage], name: String) {
        guard !isPlacingPaste else { return }
        reconcileGeneration(model.generation)
        recordImages(from: before, to: model.images, name: name)
        guard textEditor == nil else { return }
        if !(window?.firstResponder is NSText) { window?.makeFirstResponder(self) }
        selectImage(model.images.last?.id)
    }

    // MARK: Moving and resizing pictures

    private var selectedImage: InkImage? {
        guard let selectedImageID else { return nil }
        return model.images.first { $0.id == selectedImageID }
    }

    /// The picture at a page point, the topmost when they overlap.
    private func image(at point: CGPoint) -> InkImage? {
        model.images.last { $0.frame.contains(point) }
    }

    private func selectImage(_ id: String?) {
        guard id != selectedImageID else { return }
        cancelPictureDrag()
        selectionView.picture = nil
        selectedImageID = id
        layoutSelection()
        refreshCursor()
    }

    @objc private func selectPictureFromMenu(_ item: NSMenuItem) {
        guard model.isEditable, let id = item.representedObject as? String else { return }
        window?.makeFirstResponder(self)
        endTextEditing()
        selectImage(id)
    }

    private var pictureLimits: PictureLimits {
        var limits = PictureLimits(area: CGRect(x: origin.x, y: origin.y, width: bounds.width / scale, height: bounds.height / scale))
        if let pasteTarget { limits.page = pasteTarget.bounds }
        return limits
    }

    private func viewRect(_ frame: CGRect) -> CGRect {
        CGRect(x: (frame.minX - origin.x) * scale, y: (frame.minY - origin.y) * scale,
               width: frame.width * scale, height: frame.height * scale)
    }

    private func layoutSelection() {
        guard let image = selectedImage else {
            selectionView.isHidden = true
            return
        }
        selectionView.surround(viewRect(pictureDrag?.frame ?? image.frame))
        selectionView.isHidden = false
    }

    /// What a press at `point` (in this view) takes hold of on the selected picture: a corner, its inside
    /// (a nil corner), or nothing. A Command-click there still follows a link under it.
    private func grip(at point: CGPoint, _ modifiers: NSEvent.ModifierFlags) -> (image: InkImage, corner: PictureCorner?)? {
        guard model.isEditable, let image = selectedImage,
              !modifiers.contains(.command) || pdfLinks?.link(at: pagePoint(at: point)) == nil else { return nil }
        let rect = viewRect(image.frame)
        // Smaller on a small picture, so there is still an inside to move it by.
        let reach = min(10, max(4, min(rect.width, rect.height) / 4))
        let corner = PictureCorner.allCases.first {
            let handle = $0.point(of: rect)
            return abs(handle.x - point.x) <= reach && abs(handle.y - point.y) <= reach
        }
        return corner != nil || rect.contains(point) ? (image, corner) : nil
    }

    /// Moves or resizes the pressed picture to where `event` is.
    private func dragPicture(_ event: NSEvent) {
        guard var drag = pictureDrag, let image = selectedImage else { return }
        if !drag.moved {
            guard movedSincePress(event, from: drag.press) else { return }
            drag.moved = true
            // The page leaves the picture out from here on; it is drawn here instead.
            pictureToken += 1
            if let url = pasteTarget.flatMap({ try? $0.session.root.vaultFile(image.path, allowInternalSymlinks: true) }) {
                selectionView.picture = ImageFiles.cgImage(at: url)
            }
            model.movingImageID = image.id
        }
        if event.type == .leftMouseDragged { autoscroll(with: event) }
        let point = pagePoint(at: convert(event.locationInWindow, from: nil))
        let dx = point.x - drag.start.x, dy = point.y - drag.start.y
        drag.frame = if let corner = drag.corner {
            pictureLimits.resizing(drag.before, corner: corner, dx: dx, dy: dy)
        } else {
            pictureLimits.keeping(drag.before.offsetBy(dx: dx, dy: dy))
        }
        pictureDrag = drag
        layoutSelection()
    }

    private func finishPictureDrag() {
        guard let drag = pictureDrag else { return }
        pictureDrag = nil
        if drag.moved {
            let before = model.images
            model.imagesChanged(before.map { image in
                guard image.id == selectedImageID else { return image }
                var image = image
                image.frame = drag.frame
                return image
            })
            if model.images != before {
                recordImages(from: before, to: model.images, name: drag.corner == nil ? "Move Picture" : "Resize Picture")
            }
            model.movingImageID = nil
            // Keep showing it here until the page has drawn it, so it does not blink off.
            pictureToken += 1
            let token = pictureToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.pictureToken == token else { return }
                self.selectionView.picture = nil
            }
        }
        layoutSelection()
        refreshCursor()
    }

    /// Takes the selected picture off the page. Its file stays in `Attachments/`, so undo can bring it back.
    private func deleteSelectedPicture() {
        reconcileGeneration(model.generation)
        guard let id = selectedImage?.id else { return }
        selectImage(nil)
        let before = model.images
        model.imagesChanged(before.filter { $0.id != id })
        if model.images != before { recordImages(from: before, to: model.images, name: "Delete Picture") }
    }

    /// Drops a drag under way, leaving the picture where it was.
    private func cancelPictureDrag() {
        guard pictureDrag != nil else { return }
        pictureDrag = nil
        pictureToken += 1
        selectionView.picture = nil
        if model.movingImageID != nil { model.movingImageID = nil }
        layoutSelection()
        refreshCursor()
    }

    // MARK: Paste commands

    /// Edit > Paste while the page has focus.
    @objc func paste(_ sender: Any?) { pastePictures() }

    @objc private func pasteFromMenu(_ item: NSMenuItem) {
        pastePictures(at: (item.representedObject as? NSValue)?.pointValue)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(paste(_:)) ? canPaste() : true
    }

    /// Whether Command-V is the page's to take: always, unless something is being typed in. Opening a note
    /// leaves focus in the sidebar, and pasting should work without clicking (and marking) the page first.
    /// Text being typed on the page takes copied text, and leaves a picture to the page.
    private var takesPasteKey: Bool {
        guard let typing = window?.firstResponder as? NSText else { return true }
        return typing === textEditor && NSPasteboard.general.availableType(from: [.string]) == nil
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "v",
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           takesPasteKey, canPaste() {
            pastePictures()
            return true
        }
        // Command-Z and Shift-Command-Z while the page has focus (the Edit menu does the same through `undoManager`).
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard event.type == .keyDown, window?.firstResponder === self, flags.contains(.command),
              !flags.contains(.option), !flags.contains(.control),
              event.charactersIgnoringModifiers?.lowercased() == "z"
        else { return super.performKeyEquivalent(with: event) }
        if flags.contains(.shift) { redoLast() } else { undoLast() }
        return true
    }

    // MARK: First responder, window and cursor

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        isClosed = newWindow == nil
        // Leaving the page (closing the note) keeps what was being typed.
        if newWindow == nil {
            endTextEditing()
            cancelPictureDrag()
            observeScrolling(of: nil)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePDFPrefetch()
        observeScrolling(of: window == nil ? nil : enclosingScrollView)
        if window != nil, pointerMonitor == nil {
            // A tablet reports which end of the pen is near before any touch: the eraser end erases.
            pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.tabletProximity, .flagsChanged]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if event.type == .tabletProximity {
                        self.handleProximity(event)
                    } else if self.pdfLinks != nil, event.window === self.window, self.window?.firstResponder !== self {
                        // A held Command changes the cursor even before the surface has focus.
                        self.refreshCursor(modifiers: event.modifierFlags)
                    }
                }
                return event
            }
        } else if window == nil, let monitor = pointerMonitor {
            NSEvent.removeMonitor(monitor)
            pointerMonitor = nil
            tabletEraser = false
        }
    }

    override func layout() {
        super.layout()
        updatePDFPrefetch()
        laidOutScale = scale
        if let anchor = zoomAnchor, abs(scale - anchor.scale) < 0.0001 { zoomAnchor?.laidOut = true }
        applyZoomAnchor()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
    }

    private func updatePDFPrefetch() {
        let clip = window != nil && pdfLinks != nil ? enclosingScrollView?.contentView : nil
        if clip !== observedPDFClip {
            if let observedPDFClip {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observedPDFClip)
            }
            observedPDFClip = clip
            if let clip {
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(pdfClipBoundsChanged(_:)),
                                                       name: NSView.boundsDidChangeNotification, object: clip)
            }
        }
        prefetchPDFLinks()
    }

    @objc private func pdfClipBoundsChanged(_ notification: Notification) {
        prefetchPDFLinks()
    }

    private func prefetchPDFLinks() {
        let visible = visibleRect
        guard observedPDFClip != nil, let pdfLinks, !visible.isEmpty else { return }
        pdfLinks.prefetch(from: origin.y + visible.minY / scale,
                          through: origin.y + visible.maxY / scale)
    }

    private func handleProximity(_ event: NSEvent) {
        tabletEraser = event.isEnteringProximity && event.pointingDeviceType == .eraser
        refreshCursor()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    /// The tool a press uses. The Hand stays the Hand even with a tablet's eraser end near, so it never changes the page.
    private var effectiveTool: InkSurfaceTool { tool == .hand ? .hand : (tabletEraser ? .eraser : tool) }

    private static let eraserCursor: NSCursor = {
        let radius = InkEraser.screenRadius
        let size = NSSize(width: radius * 2 + 4, height: radius * 2 + 4)
        let image = NSImage(size: size, flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
            NSColor.white.setStroke()
            circle.lineWidth = 3
            circle.stroke()
            NSColor.black.setStroke()
            circle.lineWidth = 1.2
            circle.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()

    private var cursor: NSCursor {
        if pan != nil { return .closedHand }
        return switch effectiveTool {
        case .eraser: Self.eraserCursor
        case .text: .iBeam
        case .hand: .openHand
        default: .crosshair
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        refreshCursor(modifiers: event.modifierFlags)
    }

    override func mouseMoved(with event: NSEvent) {
        refreshCursor(modifiers: event.modifierFlags)
    }

    override func flagsChanged(with event: NSEvent) {
        refreshCursor(modifiers: event.modifierFlags)
        super.flagsChanged(with: event)
    }

    private func refreshCursor(modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        guard let window, window.isKeyWindow else { return }
        let mouse = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard visibleRect.contains(mouse) else { return }
        if let drag = pictureDrag {
            (drag.corner?.cursor ?? .closedHand).set()
        } else if pan == nil, let grip = grip(at: mouse, modifiers) {
            (grip.corner?.cursor ?? .openHand).set()
        } else if (pan == nil || pressedLink != nil), canFollowLink(modifiers, at: pagePoint(at: mouse)),
                  pdfLinks?.link(at: pagePoint(at: mouse)) != nil {
            NSCursor.pointingHand.set()
        } else {
            cursor.set()
        }
    }

    /// Whether a click at a page point follows a link there. A Hand click on a picture selects the picture.
    private func canFollowLink(_ modifiers: NSEvent.ModifierFlags, at point: CGPoint) -> Bool {
        if !model.isEditable || modifiers.contains(.command) { return true }
        return effectiveTool == .hand && image(at: point) == nil
    }

    private func follow(_ target: PDFLink.Target) {
        switch target {
        case .web(let url):
            NSWorkspace.shared.open(url)
        case .page(let index, let x, let y):
            let viewportTop = origin.y + visibleRect.minY / scale
            guard let scrollView = enclosingScrollView else { return }
            let clip = scrollView.contentView
            guard let targetY = pdfLinks?.pages.linkDestinationY(page: index, y: y, viewportTop: viewportTop,
                                                                viewportHeight: clip.bounds.height / scale)
            else { return }
            let local = CGPoint(x: ((x ?? origin.x) - origin.x) * scale,
                                y: (targetY - origin.y) * scale)
            let location = clip.convert(local, from: self)
            var proposed = clip.bounds
            proposed.origin.y = clip.isFlipped ? location.y : location.y - proposed.height
            if x != nil, location.x < proposed.minX || location.x > proposed.maxX {
                proposed.origin.x = location.x
            }
            scroll(to: proposed, in: scrollView)
        }
    }

    override func keyDown(with event: NSEvent) {
        if let closeFind, event.charactersIgnoringModifiers == "\u{1b}" {
            closeFind()
        } else if selectedImage != nil, event.charactersIgnoringModifiers == "\u{1b}" {
            // Gives up a drag under way first.
            if pictureDrag != nil { cancelPictureDrag() } else { selectImage(nil) }
        } else if selectedImage != nil, model.isEditable, let key = event.specialKey, [.delete, .deleteForward].contains(key),
                  event.modifierFlags.isDisjoint(with: [.command, .option, .control]) {
            deleteSelectedPicture()
        } else {
            super.keyDown(with: event)
        }
    }

    func updateFindClose(_ close: (() -> Void)?) {
        let didClose = closeFind != nil && close == nil
        closeFind = close
        if didClose {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.closeFind == nil else { return }
                self.window?.makeFirstResponder(self)
            }
        }
    }

    func revealFindRect(_ rect: CGRect?, request: Int) {
        guard rect != findRect || request != findRequest else { return }
        findRect = rect
        findRequest = request
        guard let rect else { return }
        // SwiftUI may be laying out new pages in this update.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.findRect == rect, self.findRequest == request, let scrollView = self.enclosingScrollView else { return }
            let clip = scrollView.contentView
            let local = rect.offsetBy(dx: -self.origin.x, dy: -self.origin.y)
                .applying(CGAffineTransform(scaleX: self.scale, y: self.scale))
            let match = clip.convert(local, from: self)
            var proposed = clip.bounds
            if match.minY < proposed.minY || match.maxY > proposed.maxY {
                proposed.origin.y = match.midY - proposed.height / 2
            }
            if match.minX < proposed.minX || match.maxX > proposed.maxX {
                proposed.origin.x = match.midX - proposed.width / 2
            }
            self.scroll(to: proposed, in: scrollView)
        }
    }

    // MARK: Zoom anchoring

    /// The page point to keep at a place in the scroll area's viewport while the page changes zoom. A trackpad
    /// pinch keeps it under the pointer; a zoom from the menu or a resize keeps the view's middle. At most one
    /// is pending; it is applied when this view shows the target zoom, and done once a layout has run at it.
    private struct ZoomAnchor {
        enum Kind { case pinch, centre }
        var kind: Kind
        /// Which pinch gesture made it (pinch anchors only).
        var gesture: Int
        var page: CGPoint
        var viewport: CGPoint
        var scale: CGFloat
        /// Whether a layout pass has run since this view was given the target zoom.
        var laidOut = false
        var expires: Date
    }
    private var zoomAnchor: ZoomAnchor?
    /// The scale this view was last laid out at (nil before its first layout).
    private var laidOutScale: CGFloat?
    private var pinchGesture = 0
    private var magnifying = false
    private var scrollObserver: (token: NSObjectProtocol, scrollView: NSScrollView)?

    /// The one place that decides what an asked-for zoom does to the pending anchor. `page` is the page point
    /// at `viewport` under the zoom this view shows now.
    private func anchorZoom(_ kind: ZoomAnchor.Kind, to target: CGFloat, page: CGPoint, viewport: CGPoint) {
        let live = zoomAnchor.flatMap { $0.expires > Date() ? $0 : nil }
        switch kind {
        case .centre:
            if var live {
                // A pinch keeps its own anchor; another resize before the layout only moves a centre anchor's target.
                if live.kind == .centre {
                    // Same page point, at the middle of the viewport as it is now, with a fresh lifetime.
                    live.scale = target; live.viewport = viewport; live.laidOut = false
                    live.expires = Date().addingTimeInterval(1); zoomAnchor = live
                }
                return
            }
            // Not for the opening scale: only once the page has been laid out at the scale it is changing from.
            guard laidOutScale == scale else { return }
            zoomAnchor = ZoomAnchor(kind: .centre, gesture: 0, page: page, viewport: viewport, scale: target,
                                    expires: Date().addingTimeInterval(1))
        case .pinch:
            // Within one gesture the displayed scale lags, so its first page point stays; any other anchor is replaced.
            var page = page
            if let live, live.kind == .pinch, live.gesture == pinchGesture { page = live.page }
            zoomAnchor = ZoomAnchor(kind: .pinch, gesture: pinchGesture, page: page, viewport: viewport, scale: target,
                                    expires: Date().addingTimeInterval(1))
        }
    }

    /// Pinching on the trackpad zooms the page, like the magnifier menu, keeping the page point under the pointer.
    override func magnify(with event: NSEvent) {
        switch event.phase {
        case .began: pinchGesture += 1; magnifying = true
        case .ended, .cancelled: magnifying = false
        default: magnifying = true
        }
        let clip = enclosingScrollView?.contentView
        let page = pagePoint(at: convert(event.locationInWindow, from: nil))
        let pointer = clip.map { $0.convert(event.locationInWindow, from: nil) }
        model.setZoom(model.currentZoom * (1 + event.magnification))
        let target = max(model.currentZoom, 0.01)
        guard let clip, let pointer, abs(target - scale) > 0.0001 else { return }  // clamped: nothing changes
        anchorZoom(.pinch, to: target, page: page,
                   viewport: CGPoint(x: pointer.x - clip.bounds.minX, y: pointer.y - clip.bounds.minY))
    }

    /// The user scrolling takes over from an anchor still waiting for its layout, except for scrolling that is
    /// part of (or just after) a pinch: those events are interleaved with it.
    private func userScrolled() {
        guard let anchor = zoomAnchor else { return }
        if anchor.kind == .pinch, magnifying || !anchor.laidOut { return }
        zoomAnchor = nil
    }

    override func scrollWheel(with event: NSEvent) {
        // Only a scroll that begins now counts: a wheel with no phases, or a gesture's start.
        if event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty) { userScrolled() }
        super.scrollWheel(with: event)
    }

    /// Watches one scroll view (or none) for the user starting a scroll; never more than one observer.
    private func observeScrolling(of scrollView: NSScrollView?) {
        guard scrollObserver?.scrollView !== scrollView else { return }
        scrollObserver.map { NotificationCenter.default.removeObserver($0.token) }
        scrollObserver = nil
        guard let scrollView else { return }
        let token = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.userScrolled() } }
        scrollObserver = (token, scrollView)
    }

    /// Scrolls so the anchored page point is at its place in the viewport, once this view shows the target zoom.
    /// Runs from `configure` (the zoom arrived) and `layout` (the page was laid out at it); done once a layout
    /// pass after the zoom arrived has put the point there (or it expires, if no layout ran because the page's
    /// size did not change; the first fix from `configure` has already placed it then).
    private func applyZoomAnchor() {
        guard let anchor = zoomAnchor else { return }
        guard anchor.expires > Date(), let scrollView = enclosingScrollView else { zoomAnchor = nil; return }
        guard abs(scale - anchor.scale) < 0.0001 else { return }
        let clip = scrollView.contentView
        let local = CGPoint(x: (anchor.page.x - origin.x) * scale, y: (anchor.page.y - origin.y) * scale)
        let target = clip.convert(local, from: self)
        var proposed = clip.bounds
        proposed.origin = CGPoint(x: target.x - anchor.viewport.x, y: target.y - anchor.viewport.y)
        scroll(to: proposed, in: scrollView)
        let now = clip.convert(local, from: self)
        let landed = abs(now.x - clip.bounds.minX - anchor.viewport.x) < 0.5 && abs(now.y - clip.bounds.minY - anchor.viewport.y) < 0.5
        let atEdge = clip.constrainBoundsRect(proposed).origin != proposed.origin
        if anchor.laidOut, landed || atEdge { zoomAnchor = nil }
    }

    // MARK: Moving the page around

    /// Starts moving the page from window point `start`, if it is in a scroll view.
    private func beginPan(at start: NSPoint) {
        guard let clip = enclosingScrollView?.contentView else { return }
        zoomAnchor = nil
        pan = (start, clip.bounds.origin)
        refreshCursor()
    }

    /// Scrolls so the page point that was under the pointer when the pan began is under it again, as far
    /// as the page reaches (sideways only where it is wider than the window).
    private func continuePan(_ event: NSEvent) {
        guard let pan, let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        // Both converted with the clip view as it is now, so its current scroll position cancels out.
        let from = clip.convert(pan.start, from: nil), to = clip.convert(event.locationInWindow, from: nil)
        var proposed = clip.bounds
        proposed.origin = NSPoint(x: pan.origin.x - (to.x - from.x), y: pan.origin.y - (to.y - from.y))
        scroll(to: proposed, in: scrollView)
    }

    private func scroll(to proposed: CGRect, in scrollView: NSScrollView) {
        let clip = scrollView.contentView
        let origin = clip.constrainBoundsRect(proposed).origin
        guard origin != clip.bounds.origin else { return }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }

    private func endPan() {
        guard pan != nil else { return }
        pan = nil
        refreshCursor()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard gestureOwner == nil else { return }
        // Held until it moves (a pan) or is released in place (the context menu, see `rightMouseUp`).
        gestureOwner = .secondary(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard case .secondary(let down) = gestureOwner else { return }
        if pan == nil {
            guard movedSincePress(event, from: down.locationInWindow) else { return }
            beginPan(at: down.locationInWindow)
        }
        continuePan(event)
    }

    override func rightMouseUp(with event: NSEvent) {
        guard case .secondary(let down) = gestureOwner else { return }
        gestureOwner = nil
        if pan == nil {
            super.rightMouseDown(with: down)
        } else {
            endPan()
        }
    }

    // MARK: Pointer to page

    private func pagePoint(at local: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + local.x / scale, y: origin.y + local.y / scale)
    }

    /// The pointer reading for `event`, in page points.
    private func sample(from event: NSEvent) -> InkSample {
        let local = convert(event.locationInWindow, from: nil)
        // Up to the right edge of the surface, which spans the page however wide the window shows it.
        let right = origin.x + max(bounds.width / scale, InkDocument.pageWidth)
        let point = pagePoint(at: local)
        let location = CGPoint(x: min(max(point.x, 0), right), y: max(point.y, 0))
        var force: CGFloat?
        var azimuth: CGFloat = 0
        var altitude: CGFloat = .pi / 2
        if event.subtype == .tabletPoint {
            force = CGFloat(event.pressure)
            let tilt = event.tilt
            azimuth = atan2(tilt.y, tilt.x)
            altitude = (.pi / 2) * (1 - min(1, hypot(tilt.x, tilt.y)))
        } else if event.pressure > 0, event.pressure < 1 {
            // A Force Touch trackpad. A mouse reports 0 or 1, which says nothing about how hard it is pressed.
            force = CGFloat(event.pressure)
        }
        return InkSample(location: location, time: event.timestamp, force: force, azimuth: azimuth, altitude: altitude)
    }

    // MARK: Writing

    override func mouseDown(with event: NSEvent) {
        if case .primary = gestureOwner { endInterruptedPress() }
        guard gestureOwner == nil else { return }
        gestureOwner = .primary
        reconcileGeneration(model.generation)
        let local = convert(event.locationInWindow, from: nil)
        if let grip = grip(at: local, event.modifierFlags) {
            window?.makeFirstResponder(self)
            pictureDrag = (grip.corner, pagePoint(at: local), event.locationInWindow, grip.image.frame, grip.image.frame, false)
            refreshCursor()
            return
        }
        if canFollowLink(event.modifierFlags, at: pagePoint(at: local)), let pdfLinks {
            let point = pagePoint(at: local)
            let link = pdfLinks.link(at: point)
            // A click while the page is loading starts a pan, keeping PDFKit off the event path.
            if link != nil || pdfLinks.isLoading(at: point) {
                window?.makeFirstResponder(self)
                endTextEditing()
                pressedLink = link
                beginPan(at: event.locationInWindow)
                return
            }
        }
        if !model.isEditable || effectiveTool == .hand {
            // Moving around only: no text editing or ink (choosing the Hand closed any open editor).
            window?.makeFirstResponder(self)
            beginPan(at: event.locationInWindow)
            return
        }
        let wasEditing = textEditor != nil
        window?.makeFirstResponder(self)
        endTextEditing()
        releasingPress = nil
        if selectedImage != nil {
            // A click off the selected picture just lets go of it; with a pen, a drag still writes.
            selectImage(nil)
            guard effectiveTool.inks else { return }
            releasingPress = event.locationInWindow
        }
        if effectiveTool == .text {
            // A click while typing just finishes the text; the next one places or picks text.
            guard !wasEditing else { return }
            let point = sample(from: event).location
            if let text = model.text(at: point) {
                textDrag = (text, point, model.texts, false)
            } else {
                beginTextEditing(nil, at: point)
            }
            return
        }
        previewToken += 1
        clearPreview()
        let point = sample(from: event)
        let chosen = effectiveTool
        activeTool = chosen
        activeSwatch = swatch
        activeThickness = thickness
        drawingBefore = model.drawing
        strokeGeneration = model.generation
        if chosen == .eraser {
            samples = []
            lastEraserPoint = point.location
            erase(to: point.location)
        } else {
            samples = [point]
            previewTool = chosen
            invalidate(around: [point])
        }
    }

    /// The last press never ended (its release went elsewhere, to an alert say). What it already changed on the
    /// page stays, and can be undone; anything else it was doing is dropped.
    private func endInterruptedPress() {
        gestureOwner = nil
        reconcileGeneration(model.generation)
        cancelPictureDrag()
        endPan()
        pressedLink = nil
        if let drag = textDrag, model.texts != drag.before { recordTexts(from: drag.before, to: model.texts, name: "Move Text") }
        textDrag = nil
        if activeTool == .eraser { recordErasing() }
        activeTool = nil
        drawingBefore = nil
        strokeGeneration = nil
        clearPreview()
    }

    /// Makes what this press erased one undoable change, unless the note was reloaded meanwhile.
    private func recordErasing() {
        guard strokeGeneration == model.generation, let before = drawingBefore, model.drawing != before else { return }
        record(from: before, to: model.drawing, name: "Erase")
    }

    override func mouseDragged(with event: NSEvent) {
        guard case .primary = gestureOwner else { return }
        reconcileGeneration(model.generation)
        if pictureDrag != nil {
            dragPicture(event)
            return
        }
        if let pan {
            if pressedLink != nil {
                guard movedSincePress(event, from: pan.start) else { return }
                pressedLink = nil
                refreshCursor()
            }
            continuePan(event)
            return
        }
        if var drag = textDrag {
            let point = sample(from: event).location
            let dx = point.x - drag.start.x, dy = point.y - drag.start.y
            guard drag.moved || hypot(dx, dy) * scale >= 3 else { return }
            drag.moved = true
            textDrag = drag
            // Live, without undo; the drop makes it one "Move Text". Shown rewrapped if it moved right.
            model.textsChanged(drag.before.map { text in
                guard text.id == drag.text.id else { return text }
                return InkText.moved(text, to: CGPoint(x: drag.text.x + dx, y: drag.text.y + dy))
            })
            return
        }
        guard let activeTool else { return }
        if let press = releasingPress, movedSincePress(event, from: press) { releasingPress = nil }
        let point = sample(from: event)
        if activeTool == .eraser {
            erase(to: point.location)
        } else {
            let previous = samples.last
            samples.append(point)
            invalidate(around: [previous, point].compactMap { $0 })
        }
    }

    private func movedSincePress(_ event: NSEvent, from start: CGPoint) -> Bool {
        let end = event.locationInWindow
        return hypot(end.x - start.x, end.y - start.y) >= 3
    }

    override func mouseUp(with event: NSEvent) {
        guard case .primary = gestureOwner else { return }
        gestureOwner = nil
        if let pan {
            let link = pressedLink
            pressedLink = nil
            if let link {
                if movedSincePress(event, from: pan.start) {
                    continuePan(event)
                } else {
                    selectImage(nil)
                    follow(link.target)
                }
            } else if effectiveTool == .hand, model.isEditable, !movedSincePress(event, from: pan.start) {
                selectImage(image(at: pagePoint(at: convert(event.locationInWindow, from: nil)))?.id)
            }
            endPan()
            return
        }
        reconcileGeneration(model.generation)
        if pictureDrag != nil {
            dragPicture(event)  // the last drag event can be short of where it was let go
            finishPictureDrag()
            return
        }
        if let drag = textDrag {
            textDrag = nil
            if drag.moved {
                let point = sample(from: event).location
                let target = CGPoint(x: drag.text.x + point.x - drag.start.x,
                                     y: InkText.lineAligned(drag.text.y + point.y - drag.start.y + InkText.lineHeight / 2))
                model.textsChanged(drag.before)
                model.moveText(drag.text.id, to: target)
            } else {
                beginTextEditing(drag.text, at: drag.start)
            }
            return
        }
        guard let finished = activeTool else { return }
        if finished == .eraser, model.isEditable { recordErasing() }
        activeTool = nil
        drawingBefore = nil
        strokeGeneration = nil
        guard model.isEditable else { clearPreview(); return }
        guard finished != .eraser else { return }
        if let releasingPress, !movedSincePress(event, from: releasingPress) {
            clearPreview()
            return
        }
        samples.append(sample(from: event))
        guard let stroke = InkStrokeBuilder.stroke(from: samples, tool: finished, swatch: activeSwatch,
                                                   thickness: activeThickness) else {
            clearPreview()
            return
        }
        let before = model.drawing
        var after = before
        after.strokes.append(stroke)
        model.drawingChanged(after)
        record(from: before, to: after, name: finished == .highlighter ? "Highlight" : "Stroke")
        // Keep the preview up until the page has drawn the saved stroke, so it does not blink off.
        previewToken += 1
        let token = previewToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.previewToken == token else { return }
            self.clearPreview()
        }
    }

    private func erase(to point: CGPoint) {
        let radius = InkEraser.screenRadius / scale
        if let erased = InkEraser.erasing(in: model.drawing, from: lastEraserPoint, to: point, radius: radius) {
            model.drawingChanged(erased)
        }
        lastEraserPoint = point
    }

    // MARK: Typed text

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = sample(from: event).location
        var items: [NSMenuItem] = []
        func add(_ title: String, _ action: Selector, _ object: Any) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.representedObject = object
            item.target = self
            items.append(item)
        }
        let text = model.isEditable && textEditor == nil ? model.text(at: point) : nil
        if let text {
            add("Edit Text", #selector(editTextFromMenu(_:)), text.id)
            add("Delete Text", #selector(deleteTextFromMenu(_:)), text.id)
        }
        if model.isEditable, let image = image(at: point), image.id != selectedImageID {
            add("Move or Resize Picture", #selector(selectPictureFromMenu(_:)), image.id)
        }
        if text == nil, canPaste() { add("Paste Picture", #selector(pasteFromMenu(_:)), NSValue(point: point)) }
        guard !items.isEmpty else { return super.menu(for: event) }
        let menu = NSMenu()
        menu.items = items
        return menu
    }

    @objc private func editTextFromMenu(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let text = model.texts.first(where: { $0.id == id }) else { return }
        beginTextEditing(text, at: text.origin)
    }

    @objc private func deleteTextFromMenu(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        model.removeText(id)
    }

    /// Opens an editor on `text`, or on new text at page point `point`.
    func beginTextEditing(_ text: InkText?, at point: CGPoint) {
        endTextEditing()
        selectImage(nil)
        let editing: InkText
        if let text {
            editing = text
        } else {
            let placement = InkText.placement(at: point)
            editing = InkText(text: "", origin: placement.origin, width: placement.width)
        }
        editingText = editing
        model.updateTextDraft(editing)
        model.editingTextID = editing.id
        model.isAddingText = true

        let editor = NSTextView(frame: .zero)
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.textContainerInset = .zero
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = false
        editor.isVerticallyResizable = false
        editor.isHorizontallyResizable = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.wantsLayer = true
        editor.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.7).cgColor
        editor.layer?.borderWidth = 1
        editor.layer?.cornerRadius = 3
        editor.setAccessibilityIdentifier("ink-text-editor")
        editor.setAccessibilityLabel("Text on the page")
        editor.string = editing.text
        editor.delegate = self
        textEditor = editor
        editorUndo.removeAllActions()
        addSubview(editor)
        layoutTextEditor()
        window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
    }

    /// Closes the editor, making what was typed one undoable change (emptied text is removed), unless
    /// `commit` is false.
    func endTextEditing(commit: Bool = true) {
        guard let editor = textEditor, var text = editingText else { return }
        textEditor = nil
        editingText = nil
        text.text = editor.string
        editor.delegate = nil
        if window?.firstResponder === editor { window?.makeFirstResponder(self) }
        editor.removeFromSuperview()
        model.updateTextDraft(nil)
        model.textEditorBottom = nil
        model.editingTextID = nil
        model.isAddingText = false
        guard commit else { return }
        if model.texts.contains(where: { $0.id == text.id }) {
            model.updateText(text.id, to: text.text)
        } else {
            model.addText(text.text, at: text.origin, id: text.id)
        }
    }

    /// Keeps the editor's layout in page points so zooming preserves its glyphs and line breaks.
    private func layoutTextEditor() {
        guard let editor = textEditor, let text = editingText else { return }
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = InkText.lineHeight
        style.maximumLineHeight = InkText.lineHeight
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: InkText.fontSize),
            .paragraphStyle: style,
            .foregroundColor: NSColor.textColor,
        ]
        if editor.typingAttributes[.font] as? NSFont != attributes[.font] as? NSFont {
            editor.typingAttributes = attributes
            editor.defaultParagraphStyle = style
            if let storage = editor.textStorage {
                storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            }
        }
        let size = InkTextLayout.size(editor.string, width: CGFloat(text.width))
        editor.textContainer?.containerSize = CGSize(width: size.width, height: .greatestFiniteMagnitude)
        editor.frame = CGRect(x: (CGFloat(text.x) - origin.x) * scale, y: (CGFloat(text.y) - origin.y) * scale,
                              width: size.width * scale, height: size.height * scale)
        editor.bounds = CGRect(origin: .zero, size: size)
        // The page grows to fit it. Told after this update, since this runs while SwiftUI lays the page out.
        let bottom = CGFloat(text.y) + size.height
        if model.textEditorBottom != bottom {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.textEditor === editor, self.model.textEditorBottom != bottom else { return }
                self.model.textEditorBottom = bottom
                // Once the page has grown, keep the line being typed in view (at the end of the page too).
                DispatchQueue.main.async { [weak editor] in
                    guard let editor else { return }
                    editor.scrollRangeToVisible(editor.selectedRange())
                }
            }
        }
    }

    /// The note was reloaded while text is being typed: the open editor takes the text as the reload
    /// left it (another device may have reworded or moved it), right away, so closing or saving can't
    /// put back the old wording. Nil means it was deleted elsewhere: the editor closes, adding nothing.
    func textDraftReloaded(_ draft: InkText?) {
        guard let editor = textEditor, editingText != nil else { return }
        guard let draft else {
            endTextEditing(commit: false)
            return
        }
        editingText = draft
        if editor.string != draft.text {
            editor.string = draft.text
            if let storage = editor.textStorage {
                storage.setAttributes(editor.typingAttributes, range: NSRange(location: 0, length: storage.length))
            }
            // Its typing steps were for the old wording.
            editorUndo.removeAllActions()
        }
        layoutTextEditor()
    }

    func textDidChange(_ notification: Notification) {
        guard let editor = textEditor, var text = editingText else { return }
        text.text = editor.string
        editingText = text
        model.updateTextDraft(text)
        layoutTextEditor()
    }

    func textDidEndEditing(_ notification: Notification) {
        // Focus moved elsewhere (another view or window): the text is done.
        endTextEditing()
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(cancelOperation(_:)) {
            endTextEditing()
            return true
        }
        return false
    }

    func undoManager(for view: NSTextView) -> UndoManager? { editorUndo }

    // MARK: Preview

    private func clearPreview() {
        guard !samples.isEmpty else { return }
        let area = bounds
        samples = []
        previewTool = nil
        setNeedsDisplay(area)
    }

    private func viewPoint(_ sample: InkSample) -> CGPoint {
        CGPoint(x: (sample.location.x - origin.x) * scale, y: (sample.location.y - origin.y) * scale)
    }

    private func invalidate(around points: [InkSample]) {
        let width = activeThickness.width(for: previewTool ?? .pen) * scale * 1.6 + 4
        var rect = CGRect.null
        for point in points { rect = rect.union(CGRect(origin: viewPoint(point), size: .zero)) }
        setNeedsDisplay(rect.insetBy(dx: -width, dy: -width))
    }

    private var previewColor: NSColor {
        // PencilKit shows black ink as white on a dark page; the preview follows.
        activeSwatch == .black && dark ? .white : activeSwatch.platformColor
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let drawn = previewTool, !samples.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let base = activeThickness.width(for: drawn) * scale
        let points = samples.map(viewPoint)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        if drawn == .highlighter {
            // One path, so the see-through colour does not darken where the stroke crosses itself.
            context.setStrokeColor(previewColor.withAlphaComponent(0.35).cgColor)
            context.setLineWidth(base)
            context.beginPath()
            context.move(to: points[0])
            points.dropFirst().forEach { context.addLine(to: $0) }
            if points.count == 1 { context.addLine(to: points[0]) }
            context.strokePath()
        } else {
            context.setStrokeColor(previewColor.cgColor)
            if points.count == 1 {
                context.setLineWidth(base)
                context.move(to: points[0])
                context.addLine(to: points[0])
                context.strokePath()
            }
            for index in points.indices.dropFirst() {
                let force = [samples[index - 1].force, samples[index].force].compactMap { $0 }
                let average = force.isEmpty ? nil : force.reduce(0, +) / CGFloat(force.count)
                context.setLineWidth(base * InkStrokeBuilder.widthFactor(force: average))
                context.move(to: points[index - 1])
                context.addLine(to: points[index])
                context.strokePath()
            }
        }
    }
}

// MARK: - Toolbar

/// The Mac toolbar for writing: pen, highlighter and eraser, colour and thickness, undo and redo.
struct InkSurfaceToolbar: ToolbarContent {
    @Bindable var model: InkNoteModel
    /// Whether Add Text is offered (handwritten notes; not PDFs).
    var allowsText = true

    private var swatch: Binding<InkSwatch> {
        Binding(
            get: { model.surfaceTool == .highlighter ? model.highlighterSwatch : model.penSwatch },
            set: { if model.surfaceTool == .highlighter { model.highlighterSwatch = $0 } else { model.penSwatch = $0 } }
        )
    }

    private func dot(_ swatch: InkSwatch, size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            swatch.platformColor.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            NSColor.separatorColor.setStroke()
            let outline = NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5))
            outline.lineWidth = 1
            outline.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if !model.isEditable {
                Label(NoteReadOnlyBanner.message, systemImage: "exclamationmark.triangle")
            } else {
                ForEach(InkSurfaceTool.allCases.filter { allowsText || $0 != .text }) { tool in
                    Button { model.surfaceTool = tool } label: {
                        Label(tool.label, systemImage: tool.symbol)
                            .symbolVariant(model.surfaceTool == tool ? .fill : .none)
                    }
                    .tint(model.surfaceTool == tool ? .accentColor : nil)
                    .help(tool.detail)
                    .accessibilityIdentifier(tool == .text ? "ink-add-text" : "ink-tool-\(tool.rawValue)")
                }
                Menu {
                    Picker("Colour", selection: swatch) {
                        ForEach(InkSwatch.choices(for: model.surfaceTool)) { choice in
                            Label { Text(choice.label) } icon: { Image(nsImage: dot(choice, size: 14)) }
                                .tag(choice)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label { Text("Colour") } icon: { Image(nsImage: dot(swatch.wrappedValue, size: 16)) }
                }
                .disabled(!model.surfaceTool.inks)
                .help("Ink colour")
                Menu {
                    Picker("Thickness", selection: $model.thickness) {
                        ForEach(InkThickness.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Thickness", systemImage: "lineweight")
                }
                .disabled(!model.surfaceTool.inks)
                .help("Pen and highlighter thickness")
                Button { model.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .disabled(!model.canUndo)
                    .help("Undo the last stroke")
                Button { model.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                    .disabled(!model.canRedo)
                    .help("Redo")
            }
        }
    }
}

#endif
