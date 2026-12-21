#if os(iOS)
import SwiftUI
import UIKit
import PencilKit

/// The iPad writing surface.
///
/// - Ink is PencilKit's own `PKCanvasView`, so latency, pressure, tilt, hover and palm rejection are
///   the system's (the same engine as Apple Notes).
/// - The canvas becomes first responder with the system tool picker as soon as the note appears, so
///   the Pencil writes immediately. A finger scrolls and pinches to zoom; "Draw with Finger" is in the
///   tool picker's own menu.
/// - Pencil double-tap and squeeze: while the tool picker is showing, the system handles both and
///   follows the user's choices in Settings > Apple Pencil. With the picker hidden, this controller
///   handles them itself (see `perform(_:)`), so the gestures keep working on a clean page.
/// - Add Text (toolbar): the next tap on the page opens a text editor there. A finger tap on typed
///   text edits it; holding a finger on it and dragging moves it. The keyboard bar has Done and Delete.
/// - Hand (toolbar): a finger, the Pencil or a mouse drag scrolls the page instead of writing. With
///   an attached mouse or trackpad, dragging with the secondary button scrolls it whatever the tool.
struct InkCanvasRepresentable: View {
    let model: InkNoteModel
    let root: URL
    /// Set when annotating a PDF: its pages go under the ink.
    var pdf: PDFPages?
    let generation: Int
    let paper: PaperStyle
    let showsToolPicker: Bool
    let tools: [InkPickerTool]
    /// The page zoom (`InkNoteModel.currentZoom`), which the magnifier menu changes.
    var zoom: CGFloat = 0
    /// Where a PDF was last scrolled to on this device, put back when it opens.
    var scrollMemory: PDFScrollMemory?

    var body: some View {
        Canvas(settings: self, isReadOnly: !model.isEditable)
            .safeAreaInset(edge: .top, spacing: 0) {
                if model.isReadOnly { NoteReadOnlyBanner() }
            }
    }

    private struct Canvas: UIViewControllerRepresentable {
        let settings: InkCanvasRepresentable
        let isReadOnly: Bool

        func makeUIViewController(context: Context) -> InkCanvasController {
            InkCanvasController(model: settings.model, root: settings.root, tools: settings.tools, pdf: settings.pdf,
                                scrollMemory: settings.scrollMemory)
        }

        func updateUIViewController(_ controller: InkCanvasController, context: Context) {
            controller.apply(generation: settings.generation, paper: settings.paper,
                             showsToolPicker: settings.showsToolPicker && !isReadOnly, tools: settings.tools,
                             editable: !isReadOnly)
            controller.apply(zoom: settings.zoom)
        }
    }
}

final class InkCanvasController: UIViewController, PKCanvasViewDelegate, UIPencilInteractionDelegate,
    PKToolPickerObserver, UIGestureRecognizerDelegate, UITextViewDelegate {
    private let model: InkNoteModel
    private let pdf: PDFPages?
    /// The links on the PDF's pages, followed by a finger tap.
    private let pdfLinks: PDFLinks?
    private let scrollMemory: PDFScrollMemory?
    private let canvas = InkPageCanvas()
    private let paperView = PaperLinesView()
    private let pageContent: PageContentView
    private let imageOverlay = ImageSelectionOverlay()
    private let scrubber = PDFScrubberView()
    private let spaceGuide = InsertSpaceGuideView()
    private lazy var insertSpacePan = UIPanGestureRecognizer(target: self, action: #selector(handleInsertSpace(_:)))
    /// A secondary-button (right mouse) drag moves the page around, with any tool.
    private lazy var mousePan = UIPanGestureRecognizer(target: self, action: #selector(handleMousePan(_:)))
    /// The scroll position when a secondary-button drag began.
    private var mousePanStart: CGPoint?
    /// PencilKit's own settings for the canvas's scrolling, put back when the Hand is put down.
    private var scrollDefaults: (touchTypes: [NSNumber], minimumTouches: Int)?
    private lazy var lassoWatcher = TouchWatcher { [weak self] path, touchType in self?.lassoGestureEnded(path, touchType) }
    /// Two fingers double-tapped undo, three redo. They ignore touches while the Pencil writes (see `pencilWatcher`).
    private lazy var undoTap = UITapGestureRecognizer(target: self, action: #selector(handleUndoTap))
    private lazy var redoTap = UITapGestureRecognizer(target: self, action: #selector(handleRedoTap))
    /// Knows when the Pencil is on the glass, so a resting palm's taps never undo or redo while writing.
    private lazy var pencilWatcher = PencilWatcher(onPencilDown: { [weak self] in self?.pencilDown() },
                                                   onPencilTouches: { [weak self] in self?.tracePencil($0, $1, $2) })
    /// Follows fingers on the page without taking part in any gesture, for the scroll log (see `watchFingers`).
    private lazy var fingerWatcher = FingerWatcher(onTouches: { [weak self] in self?.watchFingers($0, $1, $2) },
                                                   onReset: { [weak self] in self?.fingerTouches = [:] })

    // The tool picker holds the pens the user picked (Pens & Tools) plus the lasso and Jet's own
    // Insert Space tool, so it shows which one is active, and the Pencil's "switch to previous tool"
    // moves between all of them.
    private var tools: [InkPickerTool]
    private var lassoItem = PKToolPickerLassoItem()
    private var spaceItem = InkCanvasController.makeInsertSpaceItem()
    private var toolPicker: PKToolPicker
    /// Jet's own Pencil gestures, attached only while the tool picker is hidden: the visible picker handles them.
    private lazy var pencilInteraction = UIPencilInteraction(delegate: self)

    private var mode = InkMode.draw {
        // Another tool now owns the touches: a link tap still waiting for its page is dropped.
        didSet { if mode != oldValue { pendingLinkPoint = nil } }
    }
    /// The selected tool item, the one before it (for the Pencil's "switch to previous tool" while the
    /// picker is hidden) and the tool to go back to once a lasso or insert-space action is done.
    private var currentItemID = ""
    private var previousItemID = ""
    private var returnItemID = ""
    /// The lasso's outline (page points) while it has a selection, moved along when the selection is dragged.
    private var lassoSelection: [CGPoint]?
    /// The drawing as it was when an insert-space drag began, the line it started at (page points),
    /// and how far the strokes below may move up before they would overlap the strokes above.
    private var spaceDrag: (original: PKDrawing, images: [InkImage], texts: [InkText], lineY: CGFloat, maxUp: CGFloat)?
    /// How far (page points) the insert-space drag has moved the content below its line so far.
    private var spaceDelta: CGFloat = 0
    /// The strokes below the insert-space line while they're dragged. Lifted off the canvas into
    /// their own read-only layer and slid by scrolling that layer, so they follow the Pencil every frame
    /// without PencilKit redrawing the page (or the note saving) until the drag ends.
    /// A fresh one for each drag, so a render it reports is always for this drag's strokes.
    private var movingInk: PKCanvasView?
    private var movingInkWatcher: InkRenderWatcher?
    /// Counts insert-space drags, so a delayed step of one drag never acts on a later one.
    private var spaceDragID = 0
    /// The canvas without the lifted strokes, put on it once `movingInk` has drawn them (this drag's id).
    private var pendingLift: (id: Int, remaining: PKDrawing)?
    /// The drag whose lifted strokes stay on show until the canvas has drawn them where they landed.
    private var pendingLanding: Int?
    /// Where the finger or Pencil first touched, in canvas coordinates. A pan is only recognised after
    /// some movement, so measuring from the touch-down keeps the line where the drag really started.
    private var spaceTouchStart: CGPoint?

    /// Pictures on the page, the selected one (being moved or resized) and its frame when a drag began.
    private var images: [InkImage] = []
    private var selectedImageID: String?
    private var imageDragStart: (images: [InkImage], frame: CGRect)?
    private lazy var imageLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleImageLongPress(_:)))
    private lazy var deselectTap = UITapGestureRecognizer(target: self, action: #selector(handleDeselectTap(_:)))

    /// Typed text: the open editor and the text it edits (new text gets its id up front), whether Add
    /// Text is waiting for a tap to place it, and typed text being dragged (its start and the texts then).
    private var textEditor: InkTextEditorView?
    private var editingText: InkText?
    private var placingText = false
    private var textMove: (text: InkText, start: CGPoint, before: [InkText])?
    private lazy var placeTextTap = UITapGestureRecognizer(target: self, action: #selector(handlePlaceTextTap(_:)))
    private lazy var editTextTap = UITapGestureRecognizer(target: self, action: #selector(handleEditTextTap(_:)))
    private lazy var linkTap = UITapGestureRecognizer(target: self, action: #selector(handleLinkTap(_:)))
    /// Where (page points) a link tap landed on a page whose links were still loading; scrolling or zooming drops it.
    private var pendingLinkPoint: CGPoint?
    private var keyboardObserver: NSObjectProtocol?
    private var undoObservers: [NSObjectProtocol] = []
    private var lifecycleObservers: [NSObjectProtocol] = []

    private var appliedGeneration = -1
    /// The editability the gestures were last set for (nil before the first apply).
    private var appliedEditable: Bool?
    private var pendingToolEnd: Task<Void, Never>?
    private var paper = PaperStyle.lined
    private var pickerWanted = true
    private var laidOutWidth: CGFloat = 0
    /// Page height in page points. Only ever grows while open.
    private var pageHeight: CGFloat = 0
    /// Page width in page points: at least `InkDocument.pageWidth`, wider when the view shows more than that.
    private var pageWidth: CGFloat = InkDocument.pageWidth

    init(model: InkNoteModel, root: URL, tools: [InkPickerTool], pdf: PDFPages? = nil,
         scrollMemory: PDFScrollMemory? = nil) {
        self.model = model
        self.pdf = pdf
        pdfLinks = pdf.flatMap { $0.url == nil ? nil : PDFLinks(pages: $0) }
        self.scrollMemory = scrollMemory
        self.tools = tools
        pageContent = PageContentView(root: root)
        toolPicker = PKToolPicker()
        super.init(nibName: nil, bundle: nil)
        toolPicker = makeToolPicker()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        if let pdf {
            // PDF pages are white paper, so ink keeps its light-mode colours here even in dark mode.
            overrideUserInterfaceStyle = .light
            canvas.overrideUserInterfaceStyle = .light
            view.backgroundColor = .systemGray5
            paperView.isHidden = true
            pageContent.setPDF(pdf)
        }

        paperView.frame = view.bounds
        paperView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        paperView.isUserInteractionEnabled = false
        view.addSubview(paperView)

        canvas.accessibilityIdentifier = "ink-page-canvas"
        canvas.frame = view.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.delegate = self
        canvas.canPastePictures = { [weak self] in
            self?.model.isEditable == true && PicturePaste.carriesPicture(.general)
        }
        canvas.pastePictures = { [weak self] in self?.model.pastePictures() }
        canvas.drawingPolicy = .default
        canvas.alwaysBounceVertical = true
        canvas.showsHorizontalScrollIndicator = false
        canvas.tool = PKInkingTool(.pen, color: .label, width: 3)
        view.addSubview(canvas)
        // Pictures go inside the scroll view, behind PencilKit's own views, so ink draws over them.
        canvas.insertSubview(pageContent, at: 0)

        imageOverlay.frame = view.bounds
        imageOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageOverlay.onDelete = { [weak self] in self?.deleteSelectedImage() }
        imageOverlay.onDone = { [weak self] in self?.selectImage(nil) }
        imageOverlay.box.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handleImageMove(_:))))
        imageOverlay.handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handleImageResize(_:))))
        view.addSubview(imageOverlay)

        if pdf != nil {
            // PDFs get a draggable scroll bar (the system's indicator can't be dragged).
            scrubber.frame = view.bounds
            scrubber.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            scrubber.onScrub = { [weak self] progress in self?.scrub(to: progress) }
            scrubber.onScrubEnd = { [weak self] in self?.saveScroll() }
            scrubber.onStep = { [weak self] step in self?.scrubStep(step) }
            view.addSubview(scrubber)
            // On the controller's view so the scrubber never takes a touch that isn't on its thumb. The
            // page's own scrolling waits for it, and only when a finger lands on the thumb does it matter.
            view.addGestureRecognizer(scrubber.pan)
            canvas.panGestureRecognizer.require(toFail: scrubber.pan)
            canvas.drawingGestureRecognizer.require(toFail: scrubber.pan)
            // Backgrounding mid-drag or mid-fling doesn't pass through viewWillDisappear or a scroll end.
            lifecycleObservers = [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.saveScroll() }
                }
            }
        }

        // A finger held on a picture selects it (the Pencil keeps writing over pictures).
        imageLongPress.minimumPressDuration = 0.4
        imageLongPress.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        imageLongPress.delegate = self
        canvas.addGestureRecognizer(imageLongPress)
        deselectTap.isEnabled = false
        deselectTap.delegate = self
        canvas.addGestureRecognizer(deselectTap)

        // Add Text: the next tap (finger or Pencil) places the text. Ink is off until then.
        placeTextTap.isEnabled = false
        placeTextTap.delegate = self
        canvas.addGestureRecognizer(placeTextTap)
        // A finger tap on typed text edits it (it only takes touches that land on text, so ink never waits for it).
        editTextTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        editTextTap.delegate = self
        canvas.addGestureRecognizer(editTextTap)
        canvas.drawingGestureRecognizer.require(toFail: editTextTap)
        // A finger tap on a PDF link follows it (it only takes touches that land on a link, so ink never waits for it).
        if let pdfLinks {
            pdfLinks.didLoadPage = { [weak self] in
                guard let self else { return }
                self.prefetchLinks()
                // A tap that came before its page's links had loaded, if links are still what a tap does.
                if let point = self.pendingLinkPoint, self.pdfLinks?.isLoading(at: point) == false {
                    self.pendingLinkPoint = nil
                    if self.linkTapsAllowed { self.followLink(at: point) }
                }
            }
            linkTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            linkTap.delegate = self
            canvas.addGestureRecognizer(linkTap)
            canvas.drawingGestureRecognizer.require(toFail: linkTap)
        }
        keyboardObserver = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
        ) { [weak self] note in
            let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated { self?.keyboardMoved(to: frame) }
        }

        configureToolPicker()

        // Undo and redo (from any gesture, menu or key) end an insert-space drag first, so neither the
        // undo nor the drag's commit works from a page that's missing the lifted strokes.
        undoObservers = [Notification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                // Only this canvas's undo manager matters, and it's used on the main thread; other
                // managers may post from anywhere.
                guard Thread.isMainThread else { return }
                MainActor.assumeIsolated {
                    guard let self, let manager = note.object as? UndoManager,
                          manager === self.canvas.undoManager else { return }
                    self.cancelSpaceDrag()
                    // An eraser stroke's snapshot holds the page from before the undo: it can't judge any more.
                    self.eraserStroke = nil
                    // Strokes still on show from a drag just dropped would sit over the undone page.
                    if self.spaceDrag == nil { self.hideMovingInk() }
                }
            }
        }

        spaceGuide.frame = view.bounds
        spaceGuide.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        spaceGuide.isUserInteractionEnabled = false
        view.addSubview(spaceGuide)

        // Insert space: the Pencil drags the line, so fingers keep scrolling. (The simulator has no
        // Pencil, so there a finger drags it and scrolling takes two.)
        insertSpacePan.maximumNumberOfTouches = 1
        #if targetEnvironment(simulator)
        insertSpacePan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue),
                                            NSNumber(value: UITouch.TouchType.direct.rawValue)]
        #else
        insertSpacePan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        #endif
        insertSpacePan.isEnabled = false
        insertSpacePan.delegate = self
        canvas.addGestureRecognizer(insertSpacePan)
        // Belt and braces: ink never starts while an insert-space drag could still begin.
        canvas.drawingGestureRecognizer.require(toFail: insertSpacePan)

        // A secondary-button drag (mouse or trackpad) moves the page; a right-click that doesn't move
        // is left to whatever it does. Primary-button drags keep writing.
        mousePan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        mousePan.maximumNumberOfTouches = 1
        mousePan.delegate = self
        canvas.addGestureRecognizer(mousePan)

        // Watches lasso gestures (without taking part in them) to know when the selection is finished.
        lassoWatcher.delegate = self
        lassoWatcher.isEnabled = false
        canvas.addGestureRecognizer(lassoWatcher)

        // Two-finger double tap undoes, three-finger double tap redoes.
        undoTap.numberOfTouchesRequired = 2
        undoTap.numberOfTapsRequired = 2
        undoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        undoTap.delegate = self
        canvas.addGestureRecognizer(undoTap)
        redoTap.numberOfTouchesRequired = 3
        redoTap.numberOfTapsRequired = 2
        redoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        redoTap.delegate = self
        canvas.addGestureRecognizer(redoTap)
        // Three fingers never land at once, so two of them would undo before the third arrives:
        // undo waits until the touches can't be a three-finger redo.
        undoTap.require(toFail: redoTap)
        canvas.addGestureRecognizer(pencilWatcher)
        // On the controller's view, so it also sees fingers that land on the picture overlay or the scroll bar.
        view.addGestureRecognizer(fingerWatcher)

        updatePencilInteraction()

        model.toggleTool = { [weak self] tool in self?.toggle(tool) }
        model.undo = { [weak self] in
            self?.endTextEditing()
            self?.canvas.undoManager?.undo()
        }
        model.insertImage = { [weak self] path, pixels in self?.insertImage(path, pixelSize: pixels) }
        model.redo = { [weak self] in
            self?.endTextEditing()
            self?.canvas.undoManager?.redo()
        }
        model.beginAddingText = { [weak self] in self?.addTextCommand() }
        model.textsEdited = { [weak self] before, name in self?.textsEdited(before: before, name: name) }
        model.textDraftReloaded = { [weak self] draft in self?.textDraftReloaded(draft) }
        model.drawingReloaded = { [weak self] in
            guard let self else { return }
            self.applyDrawing(generation: self.model.generation)
            self.applyModeState()
        }
    }

    deinit {
        if let keyboardObserver { NotificationCenter.default.removeObserver(keyboardObserver) }
        undoObservers.forEach(NotificationCenter.default.removeObserver)
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Off for anything focused on the page (see `InkPageCanvas.editingInteractionConfiguration`).
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        showToolPicker(pickerWanted)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pendingLinkPoint = nil
        endTextEditing(refocus: false)
        stopPlacingText()
        cancelSpaceDrag()
        saveScroll()
        if let stuck = scrollStuck {
            DiagnosticLog.scroll.write("note closed while finger drags weren't scrolling: \(stuck.drags) drag(s) over "
                + Self.seconds(ProcessInfo.processInfo.systemUptime - stuck.since))
            scrollStuck = nil
        }
        // A finished eraser stroke's stray erasing is put back before saving on the way out.
        judgeEraserStroke(at: "note closing")
        eraserStroke = nil
        model.drawingChanged(canvas.drawing)
        model.saveNow()
        pendingToolEnd?.cancel()
        model.finishUsingCanvasTool()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        reconcileWidth()
        updatePaper()
        updateScrubber()
        prefetchLinks()
    }

    /// Fits the page to a new view width (first layout, rotation, sidebar or split-view resize): keeps the
    /// zoom (see `InkNoteModel.zoom(fitting:)`; the plain page extends sideways into a wider view) and the
    /// same place on the page. Not mid-pinch: the width stays unreconciled until the pinch ends
    /// (`scrollViewDidEndZooming`), or the next layout after it, so UIKit's own zoom is not fought.
    private func reconcileWidth() {
        let width = canvas.bounds.width
        guard width > 0, abs(width - laidOutWidth) > 0.5, !canvas.isZooming, !canvas.isZoomBouncing else { return }
        let oldZoom = max(canvas.zoomScale, 0.01)
        // The first time, a PDF opens where it was last left.
        let inset = canvas.adjustedContentInset.top
        let pageY = laidOutWidth > 0 ? max(0, canvas.contentOffset.y + inset) / oldZoom : scrollMemory?.offset ?? 0
        let pageX = laidOutWidth > 0 ? max(0, canvas.contentOffset.x) / oldZoom : 0
        laidOutWidth = width
        let fit = width / InkDocument.pageWidth
        model.viewFits(fit)
        // Pinching out past the page's width shows more of a plain page; a PDF's pages stop at the width.
        canvas.minimumZoomScale = pdf == nil ? InkNoteModel.zoomLimits.lowerBound : fit
        canvas.maximumZoomScale = InkNoteModel.zoomLimits.upperBound
        let zoom = min(max(model.zoom(fitting: fit), canvas.minimumZoomScale), canvas.maximumZoomScale)
        canvas.zoomScale = zoom
        updateContentSize()
        let wanted = CGPoint(x: pageX * zoom, y: pageY * zoom - inset)
        canvas.contentOffset = clampedOffset(wanted)
    }

    // MARK: State from SwiftUI

    /// Zooms to `zoom` from the magnifier menu (or a wider or narrower view), keeping the middle of the
    /// view on the same place on the page. Ignored mid-pinch, which sets the zoom itself when it ends.
    func apply(zoom: CGFloat) {
        guard laidOutWidth > 0, zoom > 0, !canvas.isZooming, !canvas.isZoomBouncing else { return }
        let target = min(max(zoom, canvas.minimumZoomScale), canvas.maximumZoomScale)
        let old = max(canvas.zoomScale, 0.01)
        guard abs(target - old) > 0.001 else {
            // Out of this canvas's range (a PDF can't be smaller than its width): show what it really is.
            correctZoom(from: zoom, to: target)
            return
        }
        let size = canvas.bounds.size
        let center = CGPoint(x: (canvas.contentOffset.x + size.width / 2) / old,
                             y: (canvas.contentOffset.y + size.height / 2) / old)
        canvas.zoomScale = target
        updateContentSize()
        layoutTextEditor()
        canvas.contentOffset = clampedOffset(CGPoint(x: center.x * target - size.width / 2,
                                                     y: center.y * target - size.height / 2))
        updatePaper()
        updateImageOverlay()
        correctZoom(from: zoom, to: target)
    }

    /// Shows what the canvas really is when it can't be `requested` (out of its range), unless the model has
    /// moved on from that request by the time this runs.
    private func correctZoom(from requested: CGFloat, to target: CGFloat) {
        guard abs(target - requested) > 0.001 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, abs(self.model.currentZoom - requested) < 0.001 else { return }
            self.model.setZoom(target)
        }
    }

    /// `offset` kept within the page: the canvas's scroll range, insets included.
    private func clampedOffset(_ offset: CGPoint) -> CGPoint {
        let size = canvas.bounds.size
        let inset = canvas.adjustedContentInset
        let content = canvas.contentSize
        let maxX = max(content.width - size.width + inset.right, -inset.left)
        let maxY = max(content.height - size.height + inset.bottom, -inset.top)
        return CGPoint(x: min(max(offset.x, -inset.left), maxX), y: min(max(offset.y, -inset.top), maxY))
    }

    /// A secondary-button drag: the page follows the pointer, within its scroll range. Only scrolls.
    @objc private func handleMousePan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            // Throw away any ink the press started.
            canvas.drawingGestureRecognizer.isEnabled = false
            applyModeState()
            mousePanStart = canvas.contentOffset
        case .changed:
            guard let start = mousePanStart else { return }
            let moved = pan.translation(in: view)
            canvas.contentOffset = clampedOffset(CGPoint(x: start.x - moved.x, y: start.y - moved.y))
        default:
            mousePanStart = nil
        }
    }

    func apply(generation: Int, paper: PaperStyle, showsToolPicker: Bool, tools: [InkPickerTool], editable: Bool) {
        loadViewIfNeeded()
        if tools != self.tools {
            self.tools = tools
            rebuildToolPicker()
        }
        applyDrawing(generation: generation)
        // Editability changes without a new generation (the note went missing, or the same file came back).
        if InkNoteModel.canvasNeedsEditStateRefresh(appliedEditable: appliedEditable, editable: editable) {
            appliedEditable = editable
            if InkNoteModel.canvasShouldCloseTextEditor(editable: editable, editorOpen: textEditor != nil) {
                endTextEditing(commit: false, refocus: false)
            }
            applyModeState()
        }
        if paper != self.paper {
            self.paper = paper
            updatePaper()
        }
        if showsToolPicker != pickerWanted {
            pickerWanted = showsToolPicker
            if view.window != nil { showToolPicker(showsToolPicker) }
        }
    }

    private func applyDrawing(generation: Int) {
        guard generation == model.generation, generation != appliedGeneration else { return }
        let reloaded = appliedGeneration >= 0
        appliedGeneration = generation
        if reloaded { dropStaleSnapshots() }
        eraserStroke = nil
        lastEraserStroke = nil
        canvas.drawing = model.drawing
        images = model.images
        selectImage(nil)
        pageContent.setImages(images)
        refreshTexts()
        pageHeight = 0
        updateContentSize()
        applyModeState()
        updateAccessibilityValue()
    }

    /// The note was replaced from disk (a sync). Undo steps and gestures under way hold the page as it
    /// was, and applying them would put back what the sync replaced, so they are dropped (as on the Mac).
    /// Text being typed carries on, showing the reloaded wording (see `textDraftReloaded`); closing it
    /// records a fresh change against the reloaded page only if something was typed since.
    private func dropStaleSnapshots() {
        canvas.undoManager?.removeAllActions()
        spaceDrag = nil
        spaceDragID += 1
        spaceGuide.hide()
        hideMovingInk()
        textMove = nil
        imageDragStart = nil
        applyModeState()
    }

    /// The note was reloaded while text is being typed: the open editor takes the text as the reload
    /// left it (another device may have reworded or moved it), right away, so closing or saving can't
    /// put back the old wording. Nil means it was deleted elsewhere: the editor closes, adding nothing.
    private func textDraftReloaded(_ draft: InkText?) {
        guard let editor = textEditor, editingText != nil else { return }
        guard let draft else {
            endTextEditing(commit: false, refocus: editor.isFirstResponder)
            return
        }
        editingText = draft
        if editor.text != draft.text {
            editor.text = draft.text
            editor.applyPageStyle()
            // Its typing steps were for the old wording (the reload drops the page's other steps too).
            editor.undoManager?.removeAllActions()
        }
        layoutTextEditor()
        updateContentSize()
    }

    // MARK: Tools, lasso and insert space

    private func makeToolPicker() -> PKToolPicker {
        lassoItem = PKToolPickerLassoItem()
        spaceItem = Self.makeInsertSpaceItem()
        var items: [PKToolPickerItem] = tools.filter { $0 != .ruler }.map(Self.item)
        items.append(lassoItem)
        if pdf == nil { items.append(spaceItem) }  // a PDF's pages can't make room
        if tools.contains(.ruler) { items.append(PKToolPickerRulerItem()) }
        return PKToolPicker(toolItems: items)
    }

    private static func item(_ tool: InkPickerTool) -> PKToolPickerItem {
        switch tool {
        case .pen: PKToolPickerInkingItem(type: .pen)
        case .monoline: PKToolPickerInkingItem(type: .monoline)
        case .fountainPen: PKToolPickerInkingItem(type: .fountainPen)
        case .marker: PKToolPickerInkingItem(type: .marker)
        case .pencil: PKToolPickerInkingItem(type: .pencil)
        case .watercolor: PKToolPickerInkingItem(type: .watercolor)
        case .crayon: PKToolPickerInkingItem(type: .crayon)
        case .eraser: PKToolPickerEraserItem(type: .vector)
        case .ruler: PKToolPickerRulerItem()
        }
    }

    private func configureToolPicker() {
        toolPicker.stateAutosaveName = "jet.ink.toolpicker"
        // The picker lives in its own window, so the controller's light override doesn't reach it.
        if pdf != nil { toolPicker.colorUserInterfaceStyle = .light }
        toolPicker.addObserver(canvas)
        toolPicker.addObserver(self)
        // A fresh page always starts with a writing tool, never the lasso or insert space.
        if isSpecial(toolPicker.selectedToolItemIdentifier)
            || !toolPicker.toolItems.contains(where: { $0.identifier == toolPicker.selectedToolItemIdentifier }) {
            toolPicker.selectedToolItemIdentifier = toolPicker.toolItems.first?.identifier ?? ""
        }
        currentItemID = toolPicker.selectedToolItemIdentifier
        let eraser = toolPicker.toolItems.first { $0 is PKToolPickerEraserItem }?.identifier
        previousItemID = currentItemID == eraser
            ? toolPicker.toolItems.first { $0 is PKToolPickerInkingItem }?.identifier ?? currentItemID
            : eraser ?? currentItemID
        returnItemID = currentItemID
        mode = .draw
        lassoSelection = nil
        spaceGuide.hint = nil
        applyModeState()
        if model.mode != .draw { model.mode = .draw }
        canvas.tool = toolPicker.selectedTool
    }

    /// The pens changed in Pens & Tools: swap in a picker with the new set, keeping the tool in hand if it's still there.
    private func rebuildToolPicker() {
        let selected = toolPicker.selectedToolItemIdentifier
        toolPicker.setVisible(false, forFirstResponder: canvas)
        toolPicker.removeObserver(canvas)
        toolPicker.removeObserver(self)
        toolPicker = makeToolPicker()
        if !isSpecial(selected), toolPicker.toolItems.contains(where: { $0.identifier == selected }) {
            toolPicker.selectedToolItemIdentifier = selected
        }
        configureToolPicker()
        if view.window != nil { showToolPicker(pickerWanted) }
    }

    private static func makeInsertSpaceItem() -> PKToolPickerCustomItem {
        var configuration = PKToolPickerCustomItem.Configuration(identifier: "jet.insert-space", name: "Insert Space")
        configuration.imageProvider = { _ in InsertSpaceToolImage.image }
        configuration.allowsColorSelection = false
        configuration.toolAttributeControls = []
        return PKToolPickerCustomItem(configuration: configuration)
    }

    private func isSpecial(_ identifier: String) -> Bool {
        identifier == lassoItem.identifier || identifier == spaceItem.identifier
    }

    /// The toolbar's lasso and insert-space buttons: turn that tool on, or off again if it's on.
    private func toggle(_ tool: InkMode) {
        endTextEditing()
        stopPlacingText()
        switch tool {
        case _ where tool == mode, .draw: if mode == .pan { stopPanning() } else { returnToPreviousTool() }
        case .lasso: selectItem(lassoItem.identifier)
        case .insertSpace: if pdf == nil { selectItem(spaceItem.identifier) }
        case .pan: startPanning()
        }
    }

    /// Picks up the Hand. It isn't a tool picker item, so the pen in hand stays selected underneath, and
    /// picking any tool in the picker puts the Hand down again.
    private func startPanning() {
        if mode == .lasso || mode == .insertSpace { returnToPreviousTool() }
        guard mode == .draw else { return }
        mode = .pan
        lassoSelection = nil
        selectImage(nil)
        spaceGuide.hint = "Hand: drag to move around the page. Tap the hand again to write."
        applyModeState()
        if model.mode != .pan { model.mode = .pan }
    }

    private func stopPanning() {
        guard mode == .pan else { return }
        mode = .draw
        spaceGuide.hint = nil
        applyModeState()
        if model.mode != .draw { model.mode = .draw }
    }

    private func selectItem(_ identifier: String) {
        guard !identifier.isEmpty, identifier != toolPicker.selectedToolItemIdentifier else { return }
        toolPicker.selectedToolItemIdentifier = identifier
        toolPickerSelectedToolItemDidChange(toolPicker)
    }

    /// Goes back to the tool used before the lasso or insert space.
    private func returnToPreviousTool() {
        lassoSelection = nil
        selectItem(returnItemID)
    }

    /// The picker's selection is the single source of truth for which tool is active.
    func toolPickerSelectedToolItemDidChange(_ toolPicker: PKToolPicker) {
        let identifier = toolPicker.selectedToolItemIdentifier
        guard identifier != currentItemID else {
            applyModeState()
            return
        }
        if !isSpecial(identifier), !identifier.isEmpty {
            returnItemID = identifier
        } else if !isSpecial(currentItemID) {
            returnItemID = currentItemID
        }
        previousItemID = currentItemID
        currentItemID = identifier

        let newMode: InkMode = identifier == lassoItem.identifier ? .lasso
            : identifier == spaceItem.identifier ? .insertSpace : .draw
        if newMode != mode {
            endTextEditing()
            stopPlacingText()
            mode = newMode
            lassoSelection = nil
            selectImage(nil)
            spaceGuide.hint = switch newMode {
            case .lasso: "Lasso: circle handwriting to select it. Tap outside the selection when you're done."
            case .insertSpace: "Insert space: drag down with Apple Pencil to add space, up to remove it."
            case .draw, .pan: nil
            }
        }
        applyModeState()
        // PencilKit updates the canvas from the picker too, sometimes after us; settle it again afterwards.
        DispatchQueue.main.async { self.applyModeState() }
        if model.mode != newMode { model.mode = newMode }
    }

    /// Whether a finger draws (Draw with Finger, in the app or the system's Apple Pencil settings).
    private var fingersDraw: Bool {
        canvas.drawingPolicy == .anyInput
            || (canvas.drawingPolicy == .default && toolPicker.isVisible && !UIPencilInteraction.prefersPencilOnlyDrawing)
    }

    /// Whether a finger tap may follow a PDF link: not while text is placed or typed, or the lasso or Insert Space is on.
    private var linkTapsAllowed: Bool {
        (mode == .draw || mode == .pan || !model.isEditable) && !placingText && textEditor == nil
    }

    /// Which gestures are live for the current mode.
    private func applyModeState() {
        let inserting = model.isEditable && mode == .insertSpace
        let panning = !model.isEditable || mode == .pan
        insertSpacePan.isEnabled = inserting
        // No ink while text is being placed or typed: a Pencil touch off the editor only finishes it.
        canvas.drawingGestureRecognizer.isEnabled = !inserting && !panning && !placingText && textEditor == nil
        lassoWatcher.isEnabled = model.isEditable && mode == .lasso
        // With the Hand nothing on the page can be picked up, and one finger, the Pencil or a mouse drag scrolls.
        imageLongPress.isEnabled = !panning
        let scroll = canvas.panGestureRecognizer
        if panning {
            if scrollDefaults == nil { scrollDefaults = (scroll.allowedTouchTypes, scroll.minimumNumberOfTouches) }
            scroll.allowedTouchTypes = [UITouch.TouchType.direct, .pencil, .indirect, .indirectPointer]
                .map { NSNumber(value: $0.rawValue) }
            scroll.minimumNumberOfTouches = 1
        } else if let defaults = scrollDefaults {
            scrollDefaults = nil
            scroll.allowedTouchTypes = defaults.touchTypes
            // Not the count saved on the way in: PencilKit may have changed it since (the picker showing or
            // hiding, Draw with Finger). Its rule: two fingers scroll when one finger draws, otherwise one.
            scroll.minimumNumberOfTouches = fingersDraw ? 2 : 1
        }
        #if targetEnvironment(simulator)
        canvas.panGestureRecognizer.minimumNumberOfTouches = inserting ? 2 : 1
        #endif
    }

    /// A lasso gesture on the page finished (a drag or a tap, in page points).
    private func lassoGestureEnded(_ path: [CGPoint], _ touchType: UITouch.TouchType) {
        guard mode == .lasso, let start = path.first, let end = path.last else { return }
        // Fingers only lasso when they draw; otherwise they were scrolling.
        guard touchType == .pencil || fingersDraw else { return }
        let length = zip(path, path.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        let isTap = length * max(canvas.zoomScale, 0.01) < 12

        if let selection = lassoSelection, Self.polygon(selection, contains: start) {
            // Dragging the selection moves it; a tap on it opens the edit menu.
            if !isTap {
                lassoSelection = selection.map { CGPoint(x: $0.x + end.x - start.x, y: $0.y + end.y - start.y) }
            }
        } else if isTap {
            // A tap away from the selection drops it: the lasso is done.
            returnToPreviousTool()
        } else {
            lassoSelection = path
        }
    }

    static func polygon(_ polygon: [CGPoint], contains point: CGPoint) -> Bool {
        guard polygon.count > 2 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[i], b = polygon[j]
            if (a.y > point.y) != (b.y > point.y),
               point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    @objc private func handleInsertSpace(_ pan: UIPanGestureRecognizer) {
        let zoom = max(canvas.zoomScale, 0.01)
        switch pan.state {
        case .began:
            // A picture being moved holds the page as it was: leave the page alone until it's put down.
            guard imageDragStart == nil else {
                pan.isEnabled = false
                pan.isEnabled = true
                return
            }
            let start = spaceTouchStart?.y ?? (pan.location(in: canvas).y - pan.translation(in: canvas).y)
            let lineY = start / zoom
            let drawing = canvas.drawing
            let texts = model.texts
            let frames = drawing.strokes.map(\.renderBounds) + images.map(\.frame) + texts.map(\.frame)
            let belowTop = frames.filter { $0.minY >= lineY }.map(\.minY).min() ?? lineY
            let aboveBottom = frames.filter { $0.minY < lineY }.map(\.maxY).max() ?? 0
            let maxUp = max(0, belowTop - max(aboveBottom, 0) - 4)
            hideMovingInk()  // a previous drag's strokes may still be on show
            spaceDragID += 1
            spaceDrag = (drawing, images, texts, lineY, maxUp)
            spaceDelta = 0
            liftInk(below: lineY, from: drawing)
            spaceGuide.show(lineAt: start - canvas.contentOffset.y, delta: 0)
        case .changed:
            guard let drag = spaceDrag else { return }
            let delta = max(pan.location(in: canvas).y / zoom - drag.lineY, -drag.maxUp)
            guard delta != spaceDelta else { return }
            spaceDelta = delta
            syncMovingInk()
            pageContent.setImages(Self.shifting(drag.images, below: drag.lineY, by: delta))
            pageContent.setTexts(Self.shifting(drag.texts, below: drag.lineY, by: delta), hiding: nil)
            updateSpaceGuide()
        case .ended, .cancelled, .failed:
            spaceGuide.hide()
            guard let drag = spaceDrag else { return }
            spaceDrag = nil
            let delta = max(pan.location(in: canvas).y / zoom - drag.lineY, -drag.maxUp)
            spaceDelta = delta
            guard pan.state == .ended, abs(delta) >= 1 else {
                restore(drag)
                return
            }
            // Keep the lifted strokes showing where they land until the canvas has drawn them there.
            pendingLift = nil
            syncMovingInk()
            let result = PageState(drawing: Self.shifting(drag.original, below: drag.lineY, by: delta),
                                   images: Self.shifting(drag.images, below: drag.lineY, by: delta),
                                   texts: Self.shifting(drag.texts, below: drag.lineY, by: delta))
            apply(result)
            hideMovingInk(afterCanvasRedraws: true)  // timed from the commit, not before it
            registerUndo(from: PageState(drawing: drag.original, images: drag.images, texts: drag.texts), to: result,
                         name: delta > 0 ? "Insert Space" : "Remove Space")
            updateContentSize()
            // One drag per use, then back to writing.
            returnToPreviousTool()
        default:
            break
        }
    }

    /// Moves the strokes below `lineY` off the canvas into `movingInk`, which shows them in place.
    private func liftInk(below lineY: CGFloat, from drawing: PKDrawing) {
        let moving = drawing.strokes.filter { Self.moves($0, below: lineY) }
        guard !moving.isEmpty else { return }
        // Take them off the canvas once the layer has drawn them, so they never blink out (or after a
        // moment, in case PencilKit doesn't say). The canvas's drawing callback ignores this: the note
        // keeps every stroke while the drag lasts.
        let id = spaceDragID
        pendingLift = (id, PKDrawing(strokes: drawing.strokes.filter { !Self.moves($0, below: lineY) }))
        let layer = PKCanvasView(frame: view.bounds)
        layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        layer.backgroundColor = .clear
        layer.isOpaque = false
        layer.isUserInteractionEnabled = false
        layer.drawingPolicy = .pencilOnly
        layer.contentInsetAdjustmentBehavior = .never
        layer.showsVerticalScrollIndicator = false
        layer.showsHorizontalScrollIndicator = false
        layer.accessibilityElementsHidden = true
        let watcher = InkRenderWatcher { [weak self] in self?.finishLift(id) }
        layer.delegate = watcher
        movingInk = layer
        movingInkWatcher = watcher
        view.insertSubview(layer, aboveSubview: canvas)
        syncMovingInk()
        layer.drawing = PKDrawing(strokes: moving)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.finishLift(id)
        }
    }

    private func finishLift(_ id: Int) {
        guard let lift = pendingLift, lift.id == id else { return }
        pendingLift = nil
        guard spaceDrag != nil, lift.id == spaceDragID else { return }
        canvas.drawing = lift.remaining
    }

    /// Puts the page back as it was before the drag, and drops the drag.
    private func restore(_ drag: (original: PKDrawing, images: [InkImage], texts: [InkText], lineY: CGFloat, maxUp: CGFloat)) {
        spaceDrag = nil
        spaceDragID += 1
        spaceDelta = 0
        spaceGuide.hide()
        hideMovingInk()
        if canvas.drawing != drag.original { canvas.drawing = drag.original }
        pageContent.setImages(images)
        refreshTexts()
    }

    /// Abandons an insert-space drag under way, putting the page back, before something else reads or
    /// changes it (while the drag lasts the canvas is missing the lifted strokes).
    private func cancelSpaceDrag() {
        guard let drag = spaceDrag else { return }
        restore(drag)
        // Toggling the recogniser cancels it; its handler then finds no drag and does nothing.
        let enabled = insertSpacePan.isEnabled
        insertSpacePan.isEnabled = false
        insertSpacePan.isEnabled = enabled
    }

    /// Lines `movingInk` up with the canvas (zoom and scroll), shifted by the drag so far.
    private func syncMovingInk() {
        guard let movingInk else { return }
        let zoom = max(canvas.zoomScale, 0.01)
        if movingInk.minimumZoomScale != zoom || movingInk.maximumZoomScale != zoom {
            movingInk.minimumZoomScale = min(zoom, movingInk.zoomScale)
            movingInk.maximumZoomScale = max(zoom, movingInk.zoomScale)
            movingInk.zoomScale = zoom
            movingInk.minimumZoomScale = zoom
            movingInk.maximumZoomScale = zoom
        }
        movingInk.contentSize = canvas.contentSize
        // Scrolling the layer the other way moves its strokes by the drag; it may scroll past either end.
        movingInk.contentOffset = CGPoint(x: canvas.contentOffset.x, y: canvas.contentOffset.y - spaceDelta * zoom)
    }

    /// Hides `movingInk` and lets go of its strokes, straight away or once the canvas has redrawn the page.
    private func hideMovingInk(afterCanvasRedraws: Bool = false) {
        guard afterCanvasRedraws else {
            pendingLift = nil
            pendingLanding = nil
            movingInk?.delegate = nil
            movingInk?.removeFromSuperview()
            movingInk = nil
            movingInkWatcher = nil
            return
        }
        // Normally `canvasViewDidFinishRendering` ends it; this is in case PencilKit doesn't say.
        // Armed a little later, so a render the canvas was still finishing from before the commit (the
        // page without the lifted strokes) doesn't count as the strokes having landed.
        let id = spaceDragID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.spaceDrag == nil, self.spaceDragID == id, self.movingInk != nil else { return }
            self.pendingLanding = id
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.spaceDrag == nil, self.spaceDragID == id else { return }
            self.hideMovingInk()
        }
    }

    private func updateSpaceGuide() {
        guard let drag = spaceDrag else { return }
        let zoom = max(canvas.zoomScale, 0.01)
        spaceGuide.show(lineAt: drag.lineY * zoom - canvas.contentOffset.y, delta: spaceDelta * zoom)
    }

    /// Whether Insert Space moves this stroke: it starts at or below the line.
    static func moves(_ stroke: PKStroke, below lineY: CGFloat) -> Bool {
        stroke.renderBounds.minY >= lineY
    }

    /// Every stroke that starts below `lineY` moved down by `delta` page points (up if negative).
    static func shifting(_ drawing: PKDrawing, below lineY: CGFloat, by delta: CGFloat) -> PKDrawing {
        guard delta != 0 else { return drawing }
        let move = CGAffineTransform(translationX: 0, y: delta)
        return PKDrawing(strokes: drawing.strokes.map { stroke in
            guard moves(stroke, below: lineY) else { return stroke }
            var moved = stroke
            moved.transform = stroke.transform.concatenating(move)
            return moved
        })
    }

    /// Pictures that start below `lineY` moved down by `delta` (up if negative).
    static func shifting(_ images: [InkImage], below lineY: CGFloat, by delta: CGFloat) -> [InkImage] {
        images.map { image in
            guard image.frame.minY >= lineY else { return image }
            var moved = image
            moved.frame = image.frame.offsetBy(dx: 0, dy: delta)
            return moved
        }
    }

    /// Typed text that starts below `lineY` moved down by `delta` (up if negative).
    static func shifting(_ texts: [InkText], below lineY: CGFloat, by delta: CGFloat) -> [InkText] {
        texts.map { text in
            guard CGFloat(text.y) >= lineY else { return text }
            var moved = text
            moved.y += Double(delta)
            return moved
        }
    }

    /// The page's ink, pictures and typed text, for undo.
    struct PageState {
        var drawing: PKDrawing
        var images: [InkImage]
        var texts: [InkText]
    }

    /// The page as it stands. Ends an insert-space drag under way first, so the drawing is complete.
    private var pageState: PageState {
        cancelSpaceDrag()
        return PageState(drawing: canvas.drawing, images: images, texts: model.texts)
    }

    private func apply(_ state: PageState) {
        cancelSpaceDrag()
        endTextEditing()
        if state.drawing != canvas.drawing { canvas.drawing = state.drawing }
        model.textsChanged(state.texts)
        refreshTexts()
        setImages(state.images)
        updateAccessibilityValue()
    }

    private func setImages(_ newImages: [InkImage]) {
        images = newImages
        if let id = selectedImageID, !images.contains(where: { $0.id == id }) { selectImage(nil) }
        pageContent.setImages(images)
        updateImageOverlay()
        model.imagesChanged(images)
        updateContentSize()
    }

    private func registerUndo(from old: PageState, to new: PageState, name: String) {
        guard let undoManager = canvas.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { controller in
            controller.apply(old)
            controller.registerUndo(from: new, to: old, name: name)
        }
        undoManager.setActionName(name)
    }

    // MARK: Pictures

    /// Puts a picture in the middle of what's on screen, sized to fit comfortably, and selects it.
    private func insertImage(_ path: String, pixelSize: CGSize) {
        guard model.isEditable else { return }
        let zoom = max(canvas.zoomScale, 0.01)
        let visible = CGRect(x: canvas.contentOffset.x / zoom, y: max(0, canvas.contentOffset.y) / zoom,
                             width: canvas.bounds.width / zoom, height: canvas.bounds.height / zoom)
        let natural = CGSize(width: max(pixelSize.width, 1) / 2, height: max(pixelSize.height, 1) / 2)
        let fit = min(1, 560 / natural.width, (visible.height * 0.6) / natural.height, (InkDocument.pageWidth - 80) / natural.width)
        let size = CGSize(width: max(natural.width * fit, 60), height: max(natural.height * fit, 60 * natural.height / natural.width))
        let origin = CGPoint(x: (InkDocument.pageWidth - size.width) / 2, y: max(16, visible.midY - size.height / 2))
        let image = InkImage(path: path, frame: CGRect(origin: origin, size: size))
        let before = pageState
        setImages(images + [image])
        registerUndo(from: before, to: pageState, name: "Insert Picture")
        selectImage(mode == .pan ? nil : image.id)
    }

    private func selectImage(_ id: String?) {
        if id != selectedImageID, imageDragStart != nil {
            // A move or resize under way is dropped: put the picture back where it was.
            imageDragStart = nil
            pageContent.setImages(images)
        }
        selectedImageID = id
        deselectTap.isEnabled = id != nil || textEditor != nil
        updateImageOverlay()
    }

    private func deleteSelectedImage() {
        guard let id = selectedImageID else { return }
        let before = pageState
        selectImage(nil)
        setImages(images.filter { $0.id != id })
        registerUndo(from: before, to: pageState, name: "Delete Picture")
    }

    /// Page rect -> overlay (view) rect.
    private func viewRect(forPage rect: CGRect) -> CGRect {
        let zoom = canvas.zoomScale
        let content = CGRect(x: rect.minX * zoom, y: rect.minY * zoom, width: rect.width * zoom, height: rect.height * zoom)
        return canvas.convert(content, to: view)
    }

    private func updateImageOverlay() {
        guard let id = selectedImageID, let frame = pageContent.frame(ofImage: id) else {
            imageOverlay.hide()
            return
        }
        imageOverlay.show(viewRect(forPage: frame))
    }

    private func pageImage(at point: CGPoint) -> InkImage? {
        images.last { $0.frame.contains(point) }
    }

    @objc private func handleImageLongPress(_ press: UILongPressGestureRecognizer) {
        let zoom = max(canvas.zoomScale, 0.01)
        let location = press.location(in: canvas)
        if textMove != nil || press.state == .began {
            if moveText(press, at: CGPoint(x: location.x / zoom, y: location.y / zoom)) { return }
        }
        guard press.state == .began, mode != .insertSpace else { return }
        guard let image = pageImage(at: CGPoint(x: location.x / zoom, y: location.y / zoom)) else { return }
        // Throw away any ink the finger started.
        canvas.drawingGestureRecognizer.isEnabled = false
        applyModeState()
        selectImage(image.id)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    @objc private func handleDeselectTap(_ tap: UITapGestureRecognizer) {
        if let editor = textEditor {
            // A tap off the text being typed finishes it.
            if !editor.bounds.contains(tap.location(in: editor)) { endTextEditing() }
            return
        }
        let point = tap.location(in: view)
        if !imageOverlay.box.frame.contains(point) { selectImage(nil) }
    }

    @objc private func handleImageMove(_ pan: UIPanGestureRecognizer) {
        guard let id = selectedImageID, let index = images.firstIndex(where: { $0.id == id }) else {
            imageDragStart = nil
            return
        }
        let zoom = max(canvas.zoomScale, 0.01)
        switch pan.state {
        case .began:
            cancelSpaceDrag()
            imageDragStart = (images, images[index].frame)
        case .changed:
            guard let start = imageDragStart else { return }
            let t = pan.translation(in: view)
            var frame = start.frame.offsetBy(dx: t.x / zoom, dy: t.y / zoom)
            frame.origin.x = min(max(frame.minX, -frame.width + 40), InkDocument.pageWidth - 40)
            frame.origin.y = max(frame.minY, 0)
            pageContent.setFrame(frame, ofImage: id)
            updateImageOverlay()
        case .ended, .cancelled:
            finishImageDrag(id)
        default:
            break
        }
    }

    @objc private func handleImageResize(_ pan: UIPanGestureRecognizer) {
        guard let id = selectedImageID, let index = images.firstIndex(where: { $0.id == id }) else {
            imageDragStart = nil
            return
        }
        let zoom = max(canvas.zoomScale, 0.01)
        switch pan.state {
        case .began:
            cancelSpaceDrag()
            imageDragStart = (images, images[index].frame)
        case .changed:
            guard let start = imageDragStart else { return }
            // Keeps the picture's proportions; the top-left corner stays put.
            let t = pan.translation(in: view)
            let aspect = start.frame.height / max(start.frame.width, 1)
            let width = min(max(start.frame.width + max(t.x, t.y / max(aspect, 0.01)) / zoom, 40), InkDocument.pageWidth * 1.5)
            let frame = CGRect(x: start.frame.minX, y: start.frame.minY, width: width, height: width * aspect)
            pageContent.setFrame(frame, ofImage: id)
            updateImageOverlay()
        case .ended, .cancelled:
            finishImageDrag(id)
        default:
            break
        }
    }

    private func finishImageDrag(_ id: String) {
        guard let start = imageDragStart else { return }
        imageDragStart = nil
        guard let frame = pageContent.frame(ofImage: id), let index = images.firstIndex(where: { $0.id == id }) else { return }
        guard frame != start.frame else { return }
        var updated = images
        updated[index].frame = frame
        let before = PageState(drawing: canvas.drawing, images: start.images, texts: model.texts)
        setImages(updated)
        registerUndo(from: before, to: pageState, name: "Move Picture")
    }

    // MARK: Typed text

    private func pagePoint(_ canvasPoint: CGPoint) -> CGPoint {
        let zoom = max(canvas.zoomScale, 0.01)
        return CGPoint(x: canvasPoint.x / zoom, y: canvasPoint.y / zoom)
    }

    /// The Add Text command: wait for a tap to place the text (again: stop waiting, or finish typing).
    private func addTextCommand() {
        guard model.isEditable else { return }
        if textEditor != nil {
            endTextEditing()
        } else if placingText {
            stopPlacingText()
        } else {
            if mode == .pan { stopPanning() } else if mode != .draw { returnToPreviousTool() }
            selectImage(nil)
            placingText = true
            placeTextTap.isEnabled = true
            spaceGuide.hint = "Add Text: tap the page where the text should go."
            model.isAddingText = true
            applyModeState()
        }
    }

    private func stopPlacingText() {
        guard placingText else { return }
        placingText = false
        placeTextTap.isEnabled = false
        if mode == .draw { spaceGuide.hint = nil }
        model.isAddingText = textEditor != nil
        applyModeState()
    }

    @objc private func handlePlaceTextTap(_ tap: UITapGestureRecognizer) {
        guard placingText else { return }
        let point = pagePoint(tap.location(in: canvas))
        stopPlacingText()
        beginTextEditing(model.text(at: point), at: point)
    }

    /// Loads the links of the pages on screen, so a tap on one finds it.
    private func prefetchLinks() {
        guard let pdfLinks, canvas.bounds.height > 0 else { return }
        let zoom = max(canvas.zoomScale, 0.01)
        pdfLinks.prefetch(from: canvas.contentOffset.y / zoom,
                          through: (canvas.contentOffset.y + canvas.bounds.height) / zoom)
    }

    @objc private func handleLinkTap(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, let pdfLinks else { return }
        let point = pagePoint(tap.location(in: canvas))
        if pdfLinks.isLoading(at: point) {
            _ = pdfLinks.link(at: point)  // asks for that page's links next
            pendingLinkPoint = point
        } else {
            followLink(at: point)
        }
    }

    private func followLink(at point: CGPoint) {
        guard let link = pdfLinks?.link(at: point) else { return }
        switch link.target {
        case .web(let url):
            UIApplication.shared.open(url)
        case .page(let index, let x, let y):
            let zoom = max(canvas.zoomScale, 0.01)
            let inset = canvas.adjustedContentInset
            guard let targetY = pdfLinks?.pages.linkDestinationY(
                page: index, y: y, viewportTop: (canvas.contentOffset.y + inset.top) / zoom,
                viewportHeight: (canvas.bounds.height - inset.top - inset.bottom) / zoom) else { return }
            var offset = canvas.contentOffset
            offset.y = targetY * zoom - inset.top
            if let x, x * zoom < offset.x + inset.left || x * zoom > offset.x + canvas.bounds.width - inset.right {
                offset.x = x * zoom - inset.left
            }
            pendingLinkPoint = nil
            canvas.setContentOffset(clampedOffset(offset), animated: true)
        }
    }

    @objc private func handleEditTextTap(_ tap: UITapGestureRecognizer) {
        guard let text = model.text(at: pagePoint(tap.location(in: canvas))) else { return }
        beginTextEditing(text, at: text.origin)
    }

    /// Holding a finger on typed text and dragging moves it. Returns whether the press is about text.
    private func moveText(_ press: UILongPressGestureRecognizer, at point: CGPoint) -> Bool {
        switch press.state {
        case .began:
            guard mode == .draw, textEditor == nil, let text = model.text(at: point) else { return false }
            canvas.drawingGestureRecognizer.isEnabled = false
            applyModeState()
            selectImage(nil)
            textMove = (text, point, model.texts)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .changed:
            guard let move = textMove else { return false }
            // Shown where it would land, rewrapped if it moved right.
            pageContent.showMoved(InkText.moved(move.text, to: CGPoint(x: move.text.x + point.x - move.start.x,
                                                                       y: move.text.y + point.y - move.start.y)))
        default:
            guard let move = textMove else { return false }
            textMove = nil
            let target = CGPoint(x: move.text.x + point.x - move.start.x,
                                 y: InkText.lineAligned(move.text.y + point.y - move.start.y + InkText.lineHeight / 2))
            if press.state == .ended { model.moveText(move.text.id, to: target) }
            refreshTexts()
        }
        return true
    }

    /// A text change made through the model: redraw it and make it undoable.
    private func textsEdited(before: [InkText], name: String) {
        refreshTexts()
        updateContentSize()
        let after = pageState
        registerUndo(from: PageState(drawing: after.drawing, images: after.images, texts: before), to: after, name: name)
    }

    private func refreshTexts() {
        pageContent.setTexts(model.texts, hiding: model.editingTextID)
    }

    /// Opens an editor on `text`, or on new text at page point `point`.
    private func beginTextEditing(_ text: InkText?, at point: CGPoint) {
        guard model.isEditable else { return }
        endTextEditing()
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
        refreshTexts()

        let editor = InkTextEditorView()
        editor.text = editing.text
        editor.applyPageStyle()
        editor.delegate = self
        editor.onDone = { [weak self] in self?.endTextEditing() }
        editor.onDelete = { [weak self] in
            self?.textEditor?.text = ""
            self?.endTextEditing()
        }
        textEditor = editor
        canvas.addSubview(editor)
        // PencilKit supplies its own accessibility children. Expose the active text field directly.
        view.accessibilityElements = [editor]
        deselectTap.isEnabled = true
        applyModeState()
        layoutTextEditor()
        editor.becomeFirstResponder()
    }

    /// Closes the editor, making what was typed one undoable change (emptied text is removed), unless
    /// `commit` is false. With `refocus`, the canvas takes focus back (and shows the tool picker); not
    /// when focus already went somewhere else, which it would take away again.
    private func endTextEditing(commit: Bool = true, refocus: Bool = true) {
        guard let editor = textEditor, var text = editingText else { return }
        textEditor = nil
        editingText = nil
        text.text = editor.text
        editor.delegate = nil
        editor.resignFirstResponder()
        editor.removeFromSuperview()
        view.accessibilityElements = nil
        model.updateTextDraft(nil)
        model.textEditorBottom = nil
        model.editingTextID = nil
        model.isAddingText = placingText
        deselectTap.isEnabled = selectedImageID != nil
        applyModeState()
        if commit {
            if model.texts.contains(where: { $0.id == text.id }) {
                model.updateText(text.id, to: text.text)
            } else {
                model.addText(text.text, at: text.origin, id: text.id)
            }
        }
        refreshTexts()
        updateContentSize()
        // Back to writing: the canvas takes focus again, with the tool picker.
        if refocus, view.window != nil { showToolPicker(pickerWanted) }
    }

    /// Keeps the editor's layout in page points so zooming preserves its glyphs and line breaks.
    private func layoutTextEditor() {
        guard let editor = textEditor, let text = editingText else { return }
        let zoom = max(canvas.zoomScale, 0.01)
        let size = InkTextLayout.size(editor.text, width: CGFloat(text.width))
        editor.bounds = CGRect(origin: .zero, size: size)
        editor.center = CGPoint(x: (CGFloat(text.x) + size.width / 2) * zoom, y: (CGFloat(text.y) + size.height / 2) * zoom)
        editor.transform = CGAffineTransform(scaleX: zoom, y: zoom)
        let bottom = CGFloat(text.y) + size.height
        if model.textEditorBottom != bottom { model.textEditorBottom = bottom }
    }

    func textViewDidChange(_ textView: UITextView) {
        guard textView === textEditor, var text = editingText else { return }
        text.text = textView.text
        editingText = text
        model.updateTextDraft(text)
        layoutTextEditor()
        updateContentSize()
        scrollEditorIntoView()
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        // The keyboard was put away (or focus went elsewhere): the text is done. If focus went to
        // something else (a search field, say) it stays there; only when nothing took it does the
        // canvas take it back, with the tool picker.
        guard textView === textEditor else { return }
        endTextEditing(refocus: false)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.view.window != nil, UIResponder.currentFirstResponder == nil else { return }
            self.showToolPicker(self.pickerWanted)
        }
    }

    /// Keeps the text being typed above the keyboard.
    private func keyboardMoved(to frame: CGRect?) {
        guard let frame, let window = view.window else { return }
        let local = view.convert(frame, from: window.screen.coordinateSpace)
        let overlap = max(0, view.bounds.maxY - local.minY)
        canvas.contentInset.bottom = textEditor == nil ? 0 : overlap
        scrollEditorIntoView()
    }

    private func scrollEditorIntoView() {
        guard let editor = textEditor else { return }
        // The line being typed on, with a little room around it.
        let caret = editor.selectedTextRange.map { editor.caretRect(for: $0.end) } ?? .zero
        let target = editor.convert(caret, to: canvas).insetBy(dx: 0, dy: -24)
        canvas.scrollRectToVisible(target, animated: true)
    }

    // MARK: Multi-finger taps

    // iPadOS's own three-finger gestures are off on the page and in the text editor (see
    // `editingInteractionConfiguration`), so these taps are the only finger undo and redo, typing included.
    @objc private func handleUndoTap() {
        if let editor = textEditor { editor.undoManager?.undo(); return }
        canvas.undoManager?.undo()
    }

    @objc private func handleRedoTap() {
        if let editor = textEditor { editor.undoManager?.redo(); return }
        canvas.undoManager?.redo()
    }

    /// The Pencil touched down: the page stops gliding, so it doesn't slide under the Pencil, and a finger
    /// tap under way (a palm resting as the writing starts) is dropped.
    private func pencilDown() {
        if canvas.isDecelerating, !canvas.isDragging {
            canvas.setContentOffset(canvas.contentOffset, animated: false)
        }
        resetFingerTaps()
    }

    /// When the page last actually scrolled or zoomed (a finger holding it still doesn't count).
    private var pageMovedAt: CFTimeInterval = -.infinity
    private var lastPagePosition = (offset: CGPoint.zero, zoom: CGFloat(1))

    /// Whether the page is scrolling or zooming, so whatever touches it slides across the ink.
    private var pageIsMoving: Bool { CACurrentMediaTime() - pageMovedAt < 0.15 }

    private func notePageMoved() {
        let position = (offset: canvas.contentOffset, zoom: canvas.zoomScale)
        guard position.offset != lastPagePosition.offset || position.zoom != lastPagePosition.zoom else { return }
        lastPagePosition = position
        pageMovedAt = CACurrentMediaTime()
    }

    // MARK: Stray erasing

    /// One object-eraser stroke: the drawing on the canvas when the Pencil touched down, and where the Pencil
    /// went (see `EraserGuard`). It is judged once the Pencil lifts, and again for a short while after, since
    /// PencilKit can report erasing late.
    private struct EraserStroke {
        let id: Int
        let touch: ObjectIdentifier
        let before: PKDrawing
        var trace = EraserTrace()
        var ended = false
        /// The touch was cancelled: the path may be missing its end, so it judges nothing.
        var cancelled = false
        /// The drawing last judged, so the same page isn't judged (or logged) twice.
        var judged: PKDrawing?
        /// Other touches (fingers, a palm) on the glass during the stroke: where each was first seen (page
        /// points) and its largest contact radius, for the log.
        var others: [ObjectIdentifier: (page: CGPoint, radius: CGFloat)] = [:]
    }
    private var eraserStroke: EraserStroke?
    /// The Pencil's path in the last eraser stroke, and when it lifted, kept only for the log (see
    /// `logErasingWithPen`).
    private var lastEraserStroke: (trace: EraserTrace, liftedAt: CFTimeInterval)?
    /// How long after an eraser stroke a pen's change is checked stroke by stroke, not only by count.
    private static let lateEraseWindow: CFTimeInterval = 3
    private var eraserStrokeCount = 0
    /// When erasing was last thrown away because the page moved, so the log notes it at most once a second.
    private var thrownAwayLoggedAt: CFTimeInterval = -.infinity

    /// Follows the Pencil while an object eraser is selected on a page that takes ink.
    private func tracePencil(_ touches: Set<UITouch>, _ event: UIEvent?, _ phase: UITouch.Phase) {
        guard let touch = touches.first(where: { $0.type == .pencil }) else { return }
        pencilSeenAt = max(pencilSeenAt, touch.timestamp)
        if phase == .began {
            // A new stroke: the last one is judged one final time and let go.
            judgeEraserStroke(at: "next Pencil touch")
            eraserStroke = nil
            // Not when fingers draw too: a finger's erasing isn't traced, and would look stray.
            guard (canvas.tool as? PKEraserTool)?.eraserType == .vector, mode == .draw, !fingersDraw,
                  canvas.drawingGestureRecognizer.isEnabled else { return }
            eraserStrokeCount += 1
            eraserStroke = EraserStroke(id: eraserStrokeCount, touch: ObjectIdentifier(touch), before: canvas.drawing)
        }
        // Only the touch that began this stroke, and only until it ends.
        guard var stroke = eraserStroke, stroke.touch == ObjectIdentifier(touch), !stroke.ended else { return }
        for sample in event?.coalescedTouches(for: touch) ?? [touch] {
            stroke.trace.add(page: pagePoint(sample.location(in: canvas)), screen: sample.location(in: view),
                             at: sample.timestamp)
        }
        for other in event?.allTouches ?? [] where other.type != .pencil {
            let id = ObjectIdentifier(other)
            let seen = stroke.others[id]
            stroke.others[id] = (seen?.page ?? pagePoint(other.location(in: canvas)), max(seen?.radius ?? 0, other.majorRadius))
        }
        if phase == .ended || phase == .cancelled {
            stroke.ended = true
            stroke.cancelled = phase == .cancelled
        }
        eraserStroke = stroke
        guard stroke.ended else { return }
        lastEraserStroke = (stroke.trace, CACurrentMediaTime())
        // Judged once PencilKit has handled this lift too, and let go after a short wait for late reports.
        let id = stroke.id
        DispatchQueue.main.async { [weak self] in self?.judgeEraserStroke(at: "lift") }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.eraserStroke?.id == id else { return }
            self.judgeEraserStroke(at: "1.5 s after lift")
            self.eraserStroke = nil
        }
    }

    /// Puts back what a finished eraser stroke took that the Pencil never came near, and notes it in the log.
    /// Only while the object eraser is still the tool (so a lasso delete or other edit is never judged), never
    /// during Undo or Redo, and never for a cancelled touch. `trigger` says what asked, for the log.
    private func judgeEraserStroke(at trigger: String) {
        guard let stroke = eraserStroke, stroke.ended else { return }
        let undoing = canvas.undoManager.map { $0.isUndoing || $0.isRedoing } ?? false
        guard !undoing, mode == .draw, !fingersDraw, (canvas.tool as? PKEraserTool)?.eraserType == .vector else {
            // Erasing reported after a switch to a pen is noted in `canvasViewDrawingDidChange`.
            eraserStroke = nil
            return
        }
        let drawing = canvas.drawing
        guard drawing != stroke.judged else { return }
        eraserStroke?.judged = drawing
        // The pen stroke just before may arrive after the snapshot; it counts as added, not as erasing.
        let oldStrokes = stroke.before.strokes, newStrokes = drawing.strokes
        guard let change = EraserGuard.change(old: oldStrokes, new: newStrokes) else {
            if newStrokes.count < oldStrokes.count {
                DiagnosticLog.eraser.write("left alone (page changed in other ways): "
                    + "\(oldStrokes.count) -> \(newStrokes.count) strokes, judged at \(trigger)")
            }
            return
        }
        guard change.removedCount > 0 else { return }
        let trace = stroke.trace
        let jumps = trace.jumps.map {
            DiagnosticLog.describe($0.from) + "->" + DiagnosticLog.describe($0.to) + " in \(Int($0.seconds * 1000))ms"
        }
        let others = stroke.others.values.sorted { $0.radius > $1.radius }.prefix(4).map {
            String(format: "r=%.0f at ", $0.radius) + DiagnosticLog.describe($0.page)
        }
        let width = (canvas.tool as? PKEraserTool).map { String(format: "%.1f", $0.width) } ?? "?"
        // Whether a new stroke had already started: then what PencilKit just erased may be that stroke's.
        let now = "Pencil down now \(pencilWatcher.isTouching), ink gesture "
            + Self.stateName(canvas.drawingGestureRecognizer.state)
        let context = "judged at \(trigger) (\(now)); pencil " + DiagnosticLog.describe(trace.bounds)
            + " in \(trace.runCount) run(s), \(trace.sampleCount) samples over \(Int(trace.duration * 1000))ms, "
            + "jumps [" + jumps.joined(separator: ", ") + "]; other touches \(stroke.others.count) ["
            + others.joined(separator: ", ") + "]; eraser width " + width
            + "; zoom " + String(format: "%.3f", canvas.zoomScale)
            + ", offset " + DiagnosticLog.describe(canvas.contentOffset) + ", page moving \(pageIsMoving)"
            + (change.added.isEmpty ? "" : "; \(change.added.count) stroke(s) added since it began")
        if stroke.cancelled || !trace.isClear {
            // Not sure enough to change anything; noted so the cause can be found.
            if !trace.jumps.isEmpty || stroke.cancelled {
                DiagnosticLog.eraser.write("left alone (\(stroke.cancelled ? "touch cancelled" : "unclear path")): "
                    + "\(change.removedCount) erased; " + context)
            }
            return
        }
        guard let verdict = EraserGuard.check(old: oldStrokes, new: newStrokes, change: change, trace: trace)
        else { return }
        let stray = verdict.stray.reduce(CGRect.null) { $0.union($1.renderBounds) }
        DiagnosticLog.eraser.write("put back \(verdict.stray.count) of \(verdict.removed.count) erased strokes; stray "
            + DiagnosticLog.describe(stray) + "; " + context)
        eraserStroke?.judged = verdict.repaired
        canvas.drawing = verdict.repaired
        model.drawingChanged(verdict.repaired)
        updateContentSize()
        updateAccessibilityValue()
    }

    /// Compares drawings for `logErasingWithPen`, away from the main thread so writing never waits on it.
    private static let penEraseQueue = DispatchQueue(label: "Jet.PenEraseCheck", qos: .utility)

    /// Notes strokes that vanished with a pen selected, which a pen can't do: how many, where, and how they sit
    /// against the last eraser stroke's path (stray erasing seems to follow a quick switch from the eraser,
    /// and PencilKit can report it after the next stroke has begun). Checked by count, and stroke by stroke
    /// shortly after an eraser stroke, when a late erase may come in the same change as a new stroke. The
    /// comparing happens on `penEraseQueue`; PKDrawing is a value. Changes nothing.
    private func logErasingWithPen(old: PKDrawing, new: PKDrawing, ink: PKInkingTool.InkType) {
        let now = CACurrentMediaTime()
        let last = lastEraserStroke
        let afterEraser = last.map { now - $0.liftedAt < Self.lateEraseWindow } ?? false
        // What things look like now, gathered on the main thread.
        let inkName = ink.rawValue.split(separator: ".").last.map(String.init) ?? "pen"
        let state = "Pencil down now \(pencilWatcher.isTouching), ink gesture "
            + Self.stateName(canvas.drawingGestureRecognizer.state)
        let page = "zoom " + String(format: "%.3f", canvas.zoomScale) + ", offset "
            + DiagnosticLog.describe(canvas.contentOffset) + ", page moving \(pageIsMoving)"
        Self.penEraseQueue.async {
            let oldStrokes = old.strokes, newStrokes = new.strokes
            guard newStrokes.count < oldStrokes.count || (afterEraser && newStrokes.count == oldStrokes.count)
            else { return }
            let kept = Set(newStrokes.map(EraserGuard.StrokeKey.init))
            var gone = oldStrokes.filter { !kept.contains(EraserGuard.StrokeKey($0)) }
            // With as many strokes as before, the newest one may just have snapped to a shape: not counted.
            var newestReplaced = false
            if newStrokes.count == oldStrokes.count, let newest = oldStrokes.last,
               !kept.contains(EraserGuard.StrokeKey(newest)) {
                gone.removeLast()
                newestReplaced = true
            }
            guard !gone.isEmpty else { return }
            let area = gone.reduce(CGRect.null) { $0.union($1.renderBounds) }
            var line = "\(gone.count) stroke(s) vanished with the \(inkName) selected (\(oldStrokes.count) -> "
                + "\(newStrokes.count) strokes" + (newestReplaced ? ", newest replaced too" : "") + ") at "
                + DiagnosticLog.describe(area) + "; " + state
            if let last {
                let trace = last.trace
                let index = EraserPathIndex(trace.path)
                let far = gone.filter { !EraserGuard.touched($0, by: index) }.count
                line += "; last eraser stroke lifted " + Self.seconds(now - last.liftedAt)
                    + " ago, \(far) of these never near its path " + DiagnosticLog.describe(trace.bounds)
                    + " (\(trace.runCount) run(s), \(trace.sampleCount) samples over \(Int(trace.duration * 1000))ms)"
            } else {
                line += "; no eraser stroke on this page yet"
            }
            DiagnosticLog.eraser.write(line + "; " + page)
        }
    }

    // MARK: Scroll log

    /// A finger on the page: where it landed (view points), the page's scroll and zoom then, and what its drag
    /// showed. It is judged once the finger lifts and UIKit has handled that last move too.
    private struct FingerTouch {
        let start: CGPoint
        let offset: CGPoint
        let zoom: CGFloat
        let began: TimeInterval
        var radius: CGFloat
        /// The drag (view points) when it first went `stuckDrag` mostly up or down.
        var drag: CGPoint?
        /// What things looked like then, if the page should have scrolled.
        var report: String?
        /// The page's scroll and zoom when its scroll gesture was first seen at work with this finger, and
        /// whether the page has moved from there since.
        var panStart: (offset: CGPoint, zoom: CGFloat)?
        var scrolled = false
        /// Pinching, or the PDF scroll bar: such a touch says nothing about finger scrolling either way.
        var ignored = false
    }
    private var fingerTouches: [ObjectIdentifier: FingerTouch] = [:]
    /// Finger drags that didn't move the page since it last moved: when the first one was (system uptime) and how many.
    private var scrollStuck: (since: TimeInterval, drags: Int)?
    /// How far (view points, mostly up or down) a finger drags before the page should have moved.
    private static let stuckDrag: CGFloat = 40
    /// A contact this wide (radius, points) is a palm, not a finger trying to scroll.
    private static let palmRadius: CGFloat = 25
    /// Drags written out in full per spell of not scrolling; later ones are only counted.
    private static let stuckLines = 20
    /// When a Pencil touch on the page last began, moved or lifted (touch timestamps, system uptime).
    private var pencilSeenAt: TimeInterval = -.infinity

    /// Notes finger drags that should have scrolled the page but didn't, and when scrolling works again.
    private func watchFingers(_ touches: Set<UITouch>, _ event: UIEvent?, _ phase: UITouch.Phase) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if phase == .began {
                var finger = FingerTouch(start: touch.location(in: view), offset: canvas.contentOffset,
                                         zoom: canvas.zoomScale, began: touch.timestamp, radius: touch.majorRadius)
                finger.ignored = pdf != nil && touch.view?.isDescendant(of: scrubber) == true
                fingerTouches[id] = finger
                continue
            }
            guard var finger = fingerTouches[id] else { continue }
            finger.radius = max(finger.radius, touch.majorRadius)
            // What UIKit made of the moves so far: the watcher sees each move before the scroll view handles it.
            notePanning(&finger, touch: touch)
            guard phase == .moved else {
                fingerTouches[id] = nil
                let cancelled = phase == .cancelled
                DispatchQueue.main.async { [weak self] in self?.judgeDrag(finger, cancelled: cancelled) }
                continue
            }
            let location = touch.location(in: view)
            let drag = CGPoint(x: location.x - finger.start.x, y: location.y - finger.start.y)
            if finger.drag == nil, abs(drag.y) >= Self.stuckDrag, abs(drag.y) > abs(drag.x) {
                finger.drag = drag
                if !finger.scrolled, !finger.ignored, scrollExpected(for: touch, event, radius: finger.radius) {
                    finger.report = scrollReport(touch, event, drag: drag, finger: finger)
                }
            }
            fingerTouches[id] = finger
        }
    }

    /// Notes whether the page's own scroll gesture, holding this finger, moved the page, and whether a pinch or
    /// the PDF scroll bar is at work. The page moving by itself (still gliding, say) doesn't count. `touch` is
    /// nil once the finger has lifted: then a glide the gesture left behind counts.
    private func notePanning(_ finger: inout FingerTouch, touch: UITouch?) {
        let working: [UIGestureRecognizer.State] = [.began, .changed]
        if let pinch = canvas.pinchGestureRecognizer, working.contains(pinch.state) { finger.ignored = true }
        if pdf != nil, working.contains(scrubber.pan.state) { finger.ignored = true }
        let pan = canvas.panGestureRecognizer
        // Ended too, while it still holds this finger: a quick flick can start and finish it between two looks.
        if finger.panStart == nil, let touch, touch.gestureRecognizers?.contains(where: { $0 === pan }) == true,
           (working + [.ended]).contains(pan.state) {
            finger.panStart = (canvas.contentOffset, canvas.zoomScale)
        }
        guard let start = finger.panStart else { return }
        let offset = canvas.contentOffset
        let moved = abs(offset.x - start.offset.x) > 0.5 || abs(offset.y - start.offset.y) > 0.5
            || abs(canvas.zoomScale - start.zoom) > 0.0001
        if moved || (touch == nil && canvas.isDecelerating) { finger.scrolled = true }
    }

    /// Once the finger has lifted: a long drag the page's scroll gesture never took is noted (if it should have
    /// scrolled), and one that scrolled ends a spell of not scrolling. Not once the page has closed.
    private func judgeDrag(_ finger: FingerTouch, cancelled: Bool) {
        guard view.window != nil else { return }
        var finger = finger
        notePanning(&finger, touch: nil)
        guard finger.drag != nil, !finger.ignored else { return }
        if finger.scrolled {
            scrollWorked()
        } else if finger.panStart == nil, let report = finger.report {
            scrollFailed(report, cancelled: cancelled)
            restartGestures()
        }
        // Otherwise the scroll gesture had the finger but no move was seen (it may have come before the first
        // look): unclear, so nothing is noted either way.
    }

    /// Whether this finger's drag should have moved the page. Not when it moves a picture or typed text, works
    /// in the text box, draws (Draw with Finger), is a palm, or while the Pencil is writing (which holds the page
    /// still on purpose). A Pencil touch that hasn't changed for seconds doesn't count: it may be what's stuck.
    private func scrollExpected(for touch: UITouch, _ event: UIEvent?, radius: CGFloat) -> Bool {
        guard radius < Self.palmRadius, imageDragStart == nil, textMove == nil, spaceDrag == nil else { return false }
        if let hit = touch.view {
            if hit.isDescendant(of: imageOverlay) { return false }
            if let textEditor, hit.isDescendant(of: textEditor) { return false }
        }
        let all = event?.allTouches ?? [touch]
        let live = all.filter { $0.phase != .ended && $0.phase != .cancelled }
        let now = event?.timestamp ?? touch.timestamp
        if live.contains(where: { $0.type == .pencil && now - $0.timestamp < 2 }) { return false }
        let fingers = live.filter { $0.type == .direct }.count
        if fingersDraw, model.isEditable, mode != .pan, fingers < 2 { return false }
        return true
    }

    private func scrollFailed(_ report: String, cancelled: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        var stuck = scrollStuck ?? (now, 0)
        stuck.drags += 1
        scrollStuck = stuck
        guard stuck.drags <= Self.stuckLines else {
            if stuck.drags == Self.stuckLines + 1 {
                DiagnosticLog.scroll.write("more drags that don't scroll are counted, not written")
            }
            return
        }
        let spell = stuck.drags > 1 ? " (not scrolling for " + Self.seconds(now - stuck.since) + ")" : ""
        DiagnosticLog.scroll.write("finger drag \(stuck.drags) didn't scroll" + (cancelled ? " (touch cancelled)" : "")
            + spell + ": " + report)
    }

    /// Starts the page's scroll, zoom and (with the Pencil away) ink gestures afresh, after a finger drag that
    /// should have scrolled never reached the scroll gesture. Scrolling sometimes stayed dead until another note
    /// was opened, which builds every gesture anew: one left finished or holding a touch iPadOS never ended
    /// keeps the scroll gesture from starting. What each one was doing is logged, to find which.
    private func restartGestures() {
        // Not while the page moves or another finger holds it: scrolling works then, and would be cut short.
        guard !pageIsMoving, !canvas.isDecelerating, !fingerTouches.values.contains(where: { $0.panStart != nil })
        else { return }
        let pencilAway = ProcessInfo.processInfo.systemUptime - pencilSeenAt > 2
        var gestures: [(UIGestureRecognizer, String)] = [(canvas.panGestureRecognizer, "scroll")]
        if let pinch = canvas.pinchGestureRecognizer { gestures.append((pinch, "zoom")) }
        // Ink held by a Pencil that is writing (or resting) is left alone: cutting it short would lose the stroke.
        if pencilAway { gestures.append((canvas.drawingGestureRecognizer, "ink")) }
        var restarted: [String] = []
        for (gesture, name) in gestures where gesture.isEnabled {
            restarted.append(name + " " + Self.stateName(gesture.state) + " holding \(gesture.numberOfTouches)")
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
        if !canvas.isScrollEnabled {
            restarted.append("scroll view was off")
            canvas.isScrollEnabled = true
        }
        applyModeState()
        guard (scrollStuck?.drags ?? 0) <= Self.stuckLines else { return }
        DiagnosticLog.scroll.write("restarted the page's gestures: " + restarted.joined(separator: ", ")
            + (pencilAway ? "" : "; ink left alone, the Pencil was down within 2s"))
    }

    private func scrollWorked() {
        guard let stuck = scrollStuck else { return }
        scrollStuck = nil
        DiagnosticLog.scroll.write("finger scrolls again after \(stuck.drags) drag(s) that didn't, over "
            + Self.seconds(ProcessInfo.processInfo.systemUptime - stuck.since) + "; " + scrollState)
    }

    /// The drag, every touch on the glass, the gestures holding this finger, and the page's scroll state.
    private func scrollReport(_ touch: UITouch, _ event: UIEvent?, drag: CGPoint, finger: FingerTouch) -> String {
        let now = event?.timestamp ?? touch.timestamp
        let touches = (event?.allTouches ?? [touch]).sorted { $0.timestamp < $1.timestamp }.map { other in
            var text = Self.touchTypeName(other.type) + " " + Self.phaseName(other.phase)
                + String(format: " r=%.0f at ", other.majorRadius) + DiagnosticLog.describe(other.location(in: view))
            if let view = other.view { text += " on " + String(describing: type(of: view)) }
            if let watched = fingerTouches[ObjectIdentifier(other)] {
                text += ", down " + Self.seconds(now - watched.began)
            } else {
                text += ", changed " + Self.seconds(now - other.timestamp) + " ago"
            }
            return other === touch ? "*" + text : text
        }
        let gestures = (touch.gestureRecognizers ?? []).map { gesture in
            gestureName(gesture) + " " + Self.stateName(gesture.state) + (gesture.isEnabled ? "" : " off")
        }
        return "drag " + DiagnosticLog.describe(drag) + " in " + Self.seconds(now - finger.began)
            + String(format: ", r=%.0f", finger.radius)
            + "; touches [" + touches.joined(separator: ", ") + "]"
            + "; this finger's gestures [" + gestures.joined(separator: ", ") + "]; " + scrollState
    }

    /// The page's scroll gesture and scroll view, the ink gesture, and Jet's own state.
    private var scrollState: String {
        let pan = canvas.panGestureRecognizer
        let drawing = canvas.drawingGestureRecognizer
        let inset = canvas.adjustedContentInset
        let most = pan.maximumNumberOfTouches == Int.max ? "any" : "\(pan.maximumNumberOfTouches)"
        let focus = UIResponder.currentFirstResponder.map { String(describing: type(of: $0)) } ?? "none"
        var parts = [
            "scroll gesture " + Self.stateName(pan.state) + (pan.isEnabled ? "" : " off")
                + " fingers \(pan.minimumNumberOfTouches)-\(most) types " + Self.typeNames(pan.allowedTouchTypes)
                + " holding \(pan.numberOfTouches)",
            "zoom gesture " + (canvas.pinchGestureRecognizer.map {
                Self.stateName($0.state) + ($0.isEnabled ? "" : " off") + " holding \($0.numberOfTouches)"
            } ?? "none"),
            "ink gesture " + Self.stateName(drawing.state) + (drawing.isEnabled ? "" : " off")
                + " types " + Self.typeNames(drawing.allowedTouchTypes),
            "scroll view enabled \(canvas.isScrollEnabled) touchable \(canvas.isUserInteractionEnabled)"
                + " tracking \(canvas.isTracking) dragging \(canvas.isDragging) decelerating \(canvas.isDecelerating)"
                + " zooming \(canvas.isZooming) zoom bouncing \(canvas.isZoomBouncing)",
            "page " + DiagnosticLog.describe(canvas.contentSize) + " in view " + DiagnosticLog.describe(canvas.bounds.size)
                + String(format: " insets %.0f/%.0f offset ", inset.top, inset.bottom)
                + DiagnosticLog.describe(canvas.contentOffset)
                + String(format: " zoom %.3f (%.3f-%.3f)", canvas.zoomScale, canvas.minimumZoomScale, canvas.maximumZoomScale),
            "jet \(pdf == nil ? "ink page" : "PDF") mode \(mode) editable \(model.isEditable) adding text \(placingText)"
                + " text box \(textEditor != nil) picture selected \(selectedImageID != nil) fingers draw \(fingersDraw)"
                + " picker \(toolPicker.isVisible) focus \(focus)",
        ]
        if pdf != nil {
            parts.append("scroll bar hidden \(scrubber.isHidden) gesture " + Self.stateName(scrubber.pan.state))
        }
        return parts.joined(separator: "; ")
    }

    /// Jet's and PencilKit's gestures by role; anything else by its class.
    private func gestureName(_ gesture: UIGestureRecognizer) -> String {
        var named: [(UIGestureRecognizer?, String)] = [
            (canvas.panGestureRecognizer, "scroll"), (canvas.pinchGestureRecognizer, "zoom"),
            (canvas.drawingGestureRecognizer, "ink"), (undoTap, "undo tap"), (redoTap, "redo tap"),
            (editTextTap, "text tap"), (linkTap, "link tap"), (imageLongPress, "long press"),
            (deselectTap, "deselect tap"), (placeTextTap, "place text tap"), (insertSpacePan, "insert space"),
            (mousePan, "mouse drag"), (lassoWatcher, "lasso watcher"), (pencilWatcher, "Pencil watcher"),
            (fingerWatcher, "finger watcher"),
        ]
        if pdf != nil { named.append((scrubber.pan, "scroll bar")) }
        return named.first { $0.0 === gesture }?.1 ?? String(describing: type(of: gesture))
    }

    private static func stateName(_ state: UIGestureRecognizer.State) -> String {
        switch state {
        case .possible: "possible"
        case .began: "began"
        case .changed: "changed"
        case .ended: "ended"
        case .cancelled: "cancelled"
        case .failed: "failed"
        @unknown default: "state \(state.rawValue)"
        }
    }

    private static func phaseName(_ phase: UITouch.Phase) -> String {
        switch phase {
        case .began: "began"
        case .moved: "moved"
        case .stationary: "still"
        case .ended: "ended"
        case .cancelled: "cancelled"
        case .regionEntered, .regionMoved, .regionExited: "hover"
        @unknown default: "phase \(phase.rawValue)"
        }
    }

    private static func touchTypeName(_ type: UITouch.TouchType) -> String {
        switch type {
        case .direct: "finger"
        case .indirect: "indirect"
        case .pencil: "Pencil"
        case .indirectPointer: "pointer"
        @unknown default: "type \(type.rawValue)"
        }
    }

    private static func typeNames(_ types: [NSNumber]) -> String {
        "[" + types.map { UITouch.TouchType(rawValue: $0.intValue).map(touchTypeName) ?? "\($0)" }
            .joined(separator: ",") + "]"
    }

    private static func seconds(_ interval: TimeInterval) -> String { String(format: "%.1fs", interval) }

    private func resetFingerTaps() {
        for tap in [undoTap, redoTap] where tap.state == .possible {
            tap.isEnabled = false
            tap.isEnabled = true
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === undoTap || gestureRecognizer === redoTap {
            // Focus elsewhere (the sidebar's search field, say) keeps iPadOS's own three-finger gestures,
            // which act on that field; Jet's taps stay out so the two never fire together.
            if let focused = UIResponder.currentFirstResponder, focused !== canvas, focused !== textEditor { return false }
            // A palm resting while writing, or lifted just after, isn't a finger tap.
            return !pencilWatcher.isWriting(at: touch.timestamp)
        }
        if gestureRecognizer === editTextTap {
            guard mode == .draw, !placingText, textEditor == nil else { return false }
            return model.text(at: pagePoint(touch.location(in: canvas))) != nil
        }
        if gestureRecognizer === linkTap {
            // A newer touch replaces a tap still waiting for its page's links.
            pendingLinkPoint = nil
            guard linkTapsAllowed, let pdfLinks else { return false }
            let point = pagePoint(touch.location(in: canvas))
            if model.isEditable, mode == .draw {
                // Fingers that draw, and typed text (editTextTap's), keep their touches.
                if fingersDraw || model.text(at: point) != nil { return false }
            }
            // A page whose links are still loading takes the tap too; it's followed once they arrive.
            return pdfLinks.link(at: point) != nil || pdfLinks.isLoading(at: point)
        }
        if gestureRecognizer === lassoWatcher { lassoWatcher.zoom = canvas.zoomScale }
        // A picture being moved or resized holds the page as it was; Insert Space waits for it.
        if gestureRecognizer === insertSpacePan, imageDragStart != nil { return false }
        if gestureRecognizer === insertSpacePan, spaceDrag == nil {
            spaceTouchStart = touch.location(in: canvas)
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        // Only secondary-button (right mouse) drags move the page this way; primary ones write as usual.
        gestureRecognizer === mousePan ? event.buttonMask.contains(.secondary) : true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Let the taps be seen alongside scrolling and zooming, which also start with two fingers.
        true
    }

    private func showToolPicker(_ visible: Bool) {
        toolPicker.setVisible(visible, forFirstResponder: canvas)
        canvas.becomeFirstResponder()
        updatePencilInteraction()
    }

    // MARK: Page geometry

    private func updateContentSize() {
        guard laidOutWidth > 0 else { return }
        let zoom = canvas.zoomScale
        var bounds = images.reduce(canvas.drawing.bounds) { $0.union($1.frame) }
        bounds = model.texts.reduce(bounds) { $0.union($1.frame) }
        if let draft = model.textDraft { bounds = bounds.union(draft.frame) }
        var inkBottom = bounds.isNull ? 0 : InkCanvasGeometry.finite(bounds.maxY)
        // The open editor, which can be a line or two taller than its text on the page.
        if textEditor != nil, let editorBottom = model.textEditorBottom { inkBottom = max(inkBottom, editorBottom) }
        if let pdf {
            pageHeight = max(pdf.height, inkBottom + 40)
        } else {
            // Always leave most of a screen of fresh paper below the last stroke.
            pageHeight = max(pageHeight, inkBottom + 900, canvas.bounds.height / max(zoom, 0.01) + 300)
        }
        // As wide as the view at this zoom (the plain page extends sideways into it), and wide enough for
        // whatever is already there.
        let visibleWidth = pdf == nil ? canvas.bounds.width / max(zoom, 0.01) : 0
        pageWidth = max(InkDocument.pageWidth, visibleWidth, bounds.isNull || pdf != nil ? 0 : InkCanvasGeometry.finite(bounds.maxX))
        // Far-flung or non-finite coordinates must not make an enormous canvas: bound the page.
        pageHeight = InkCanvasGeometry.clampedPageHeight(pageHeight)
        pageWidth = max(InkDocument.pageWidth, InkCanvasGeometry.clampedPageWidth(pageWidth))
        let size = InkCanvasGeometry.contentSize(pageWidth: pageWidth, pageHeight: pageHeight, zoom: zoom)
        if abs(canvas.contentSize.width - size.width) > 0.5 || abs(canvas.contentSize.height - size.height) > 0.5 {
            canvas.contentSize = size
        }
        pageContent.layout(pageSize: CGSize(width: pageWidth, height: pageHeight), zoom: zoom)
    }

    private func updatePaper() {
        paperView.update(style: paper, zoom: canvas.zoomScale, offset: canvas.contentOffset)
    }

    // MARK: PKCanvasViewDelegate / UIScrollViewDelegate

    func canvasViewDidFinishRendering(_ canvasView: PKCanvasView) {
        // The canvas now shows where Insert Space put the strokes: the layer showing them can go.
        if let landing = pendingLanding, landing == spaceDragID, spaceDrag == nil { hideMovingInk() }
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        // Insert Space has lifted some strokes off the canvas for the drag; they're still in the note.
        if spaceDrag != nil { return }
        // An eraser resting on the glass while the page scrolls sweeps a line through everything that
        // passes under it, far from where it was meant to erase: such erasing (whole strokes or pixels)
        // is put back. An eraser adds nothing, so any change it makes then is that sweep.
        // Undo and Redo change the page on purpose, whatever tool is selected. So does a pen stroke PencilKit
        // finishes only after a quick switch to the eraser: a change that only adds strokes is kept.
        let undoing = canvasView.undoManager.map { $0.isUndoing || $0.isRedoing } ?? false
        if pageIsMoving, !undoing, canvasView.tool is PKEraserTool, canvasView.drawing != model.drawing,
           !Self.onlyAddsStrokes(from: model.drawing, to: canvasView.drawing) {
            let now = CACurrentMediaTime()
            if now - thrownAwayLoggedAt > 1 {
                thrownAwayLoggedAt = now
                DiagnosticLog.eraser.write("threw away erasing while the page moved (last moved "
                    + "\(Int((now - pageMovedAt) * 1000))ms ago): \(model.drawing.strokes.count) -> "
                    + "\(canvasView.drawing.strokes.count) strokes; zoom " + String(format: "%.3f", canvas.zoomScale)
                    + ", offset " + DiagnosticLog.describe(canvas.contentOffset))
            }
            canvasView.drawing = model.drawing
            return
        }
        // A pen never erases: strokes that vanish while one is selected are noted (off the main thread).
        if !undoing, mode == .draw, let pen = canvasView.tool as? PKInkingTool {
            logErasingWithPen(old: model.drawing, new: canvasView.drawing, ink: pen.inkType)
        }
        // The object eraser sometimes takes a thin stripe of strokes the Pencil never came near, with the page
        // still: a late report of a finished eraser stroke is judged before it is kept (see `judgeEraserStroke`).
        if eraserStroke?.ended == true {
            judgeEraserStroke(at: "late report")
            if canvasView.drawing == model.drawing { return }
        }
        // Deleting or cutting the lassoed handwriting from its menu ends the lasso too.
        if mode == .lasso, lassoSelection != nil, canvasView.drawing.strokes.count < model.drawing.strokes.count {
            DispatchQueue.main.async { self.returnToPreviousTool() }
        }
        model.drawingChanged(canvasView.drawing)
        updateContentSize()
        updateAccessibilityValue()
    }

    /// Whether `new` is `old` with strokes added at the end and nothing removed or changed.
    private static func onlyAddsStrokes(from old: PKDrawing, to new: PKDrawing) -> Bool {
        let oldStrokes = old.strokes, newStrokes = new.strokes
        guard newStrokes.count > oldStrokes.count,
              let change = EraserGuard.change(old: oldStrokes, new: newStrokes) else { return false }
        return change.removedCount == 0
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        notePageMoved()
        pendingLinkPoint = nil
        prefetchLinks()
        syncMovingInk()
        updateSpaceGuide()
        updatePaper()
        updateImageOverlay()
        updateAccessibilityValue(drawingChanged: false)
        updateScrubber()
    }

    /// The content offsets of the top and the bottom of the PDF.
    private var scrollRange: ClosedRange<CGFloat> {
        let top = -canvas.adjustedContentInset.top
        return top...max(top, clampedOffset(CGPoint(x: 0, y: CGFloat.greatestFiniteMagnitude)).y)
    }

    /// The page at the top of the view when the PDF is at its top, and at the bottom when it is at its bottom.
    private func scrubberPage(progress: CGFloat) -> Int {
        guard let pdf, !pdf.frames.isEmpty else { return 1 }
        let pageY = (canvas.contentOffset.y + canvas.bounds.height * progress) / max(canvas.zoomScale, 0.01)
        return (pdf.frames.firstIndex { $0.maxY >= pageY } ?? pdf.frames.count - 1) + 1
    }

    private func updateScrubber() {
        guard let pdf, laidOutWidth > 0 else { return }
        let range = scrollRange
        let length = range.upperBound - range.lowerBound
        let progress = length > 0 ? (canvas.contentOffset.y - range.lowerBound) / length : 0
        scrubber.update(progress: progress, page: scrubberPage(progress: progress), of: pdf.frames.count,
                        scrollable: length > 1)
        // The system's indicator stays whenever the scroll bar isn't shown.
        canvas.showsVerticalScrollIndicator = scrubber.isHidden
    }

    /// The scroll bar was dragged to `progress` (0...1) down the PDF.
    private func scrub(to progress: CGFloat) {
        let range = scrollRange
        canvas.contentOffset = CGPoint(x: canvas.contentOffset.x,
                                       y: range.lowerBound + progress * (range.upperBound - range.lowerBound))
        scrubber.showPage(scrubberPage(progress: progress), of: pdf?.frames.count ?? 1)
    }

    /// VoiceOver: moves to the top of the next (1) or previous (-1) page.
    private func scrubStep(_ step: Int) {
        guard let pdf else { return }
        // The nearest page top past where the view is now, so every step moves (the last pages can't scroll
        // to their own top, and clamping to the end must not make a step land where it started).
        let inset = canvas.adjustedContentInset.top
        let tops = pdf.frames.map { $0.minY * canvas.zoomScale - inset }
        let now = canvas.contentOffset.y
        let target = step > 0 ? tops.first { $0 > now + 1 } : tops.last { $0 < now - 1 }
        guard let target else { return }
        canvas.setContentOffset(clampedOffset(CGPoint(x: canvas.contentOffset.x, y: target)), animated: false)
        saveScroll()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { saveScroll() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { saveScroll() }

    /// Remembers where a PDF is scrolled to (in page points), for the next time it opens.
    private func saveScroll() {
        guard let scrollMemory, laidOutWidth > 0 else { return }
        scrollMemory.save(max(0, canvas.contentOffset.y + canvas.adjustedContentInset.top) / max(canvas.zoomScale, 0.01))
    }

    /// The stroke count in the accessibility value, and when it was counted: reading `canvas.drawing` copies the
    /// whole drawing, so scrolling recounts at most twice a second (a drawing change always does).
    private var countedStrokes = (count: 0, at: -CFTimeInterval.infinity)

    /// How much is written and where the page is scrolled to, e.g. "3 strokes, scroll y 120".
    private func updateAccessibilityValue(drawingChanged: Bool = true) {
        let now = CACurrentMediaTime()
        if drawingChanged || now - countedStrokes.at > 0.5 {
            countedStrokes = (canvas.drawing.strokes.count, now)
        }
        let count = countedStrokes.count
        canvas.accessibilityValue = (count == 1 ? "1 stroke" : "\(count) strokes")
            + ", scroll y \(Int(canvas.contentOffset.y.rounded()))"
            + ", zoom \(String(format: "%.3f", canvas.zoomScale))"
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        notePageMoved()
        pendingLinkPoint = nil
        prefetchLinks()
        updateAccessibilityValue(drawingChanged: false)
        pageContent.layout(pageSize: CGSize(width: pageWidth, height: pageHeight), zoom: canvas.zoomScale)
        syncMovingInk()
        updateSpaceGuide()
        layoutTextEditor()
        updatePaper()
        updateImageOverlay()
    }

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        pendingToolEnd?.cancel()
        pendingToolEnd = nil
        model.isUsingCanvasTool = true
        // Writing elsewhere puts the picture down, and finishes typed text.
        if selectedImageID != nil { selectImage(nil) }
        endTextEditing()
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        // PencilKit delivers final pressure samples after tool-end and sometimes sends no drawing callback.
        // shortcut: allow one second for that callback, revisit if PencilKit exposes a completion signal.
        pendingToolEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.pendingToolEnd = nil
            self.model.finishUsingCanvasTool()
        }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        model.setZoom(scale)
        layoutTextEditor()
        updateContentSize()
        updatePaper()
        updateImageOverlay()
        // A width change that came mid-pinch (rotation, sidebar) is handled now.
        reconcileWidth()
        saveScroll()
    }

    // MARK: Apple Pencil double-tap and squeeze

    func toolPickerVisibilityDidChange(_ toolPicker: PKToolPicker) {
        updatePencilInteraction()
        // PencilKit sets the scroll gesture's finger count again when the picker shows or hides; the Hand (or
        // a read-only page) keeps its own once PencilKit is done.
        if scrollDefaults != nil { DispatchQueue.main.async { self.applyModeState() } }
    }

    /// One handler at a time: Apple's picker while it's visible (tool switches and the squeeze palette),
    /// Jet while it's hidden.
    private func updatePencilInteraction() {
        let attached = pencilInteraction.view != nil
        if toolPicker.isVisible, attached {
            view.removeInteraction(pencilInteraction)
        } else if !toolPicker.isVisible, !attached {
            view.addInteraction(pencilInteraction)
        }
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard model.isEditable else { return }
        perform(UIPencilInteraction.preferredTapAction)
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended, model.isEditable else { return }
        perform(UIPencilInteraction.preferredSqueezeAction)
    }

    /// Follows what the user chose in Settings > Apple Pencil (used while the tool picker is hidden;
    /// the visible picker handles the Pencil itself, lasso and Insert Space included).
    private func perform(_ action: UIPencilPreferredAction) {
        switch action {
        case .switchEraser:
            let eraser = toolPicker.toolItems.first { $0 is PKToolPickerEraserItem }?.identifier ?? ""
            selectItem(currentItemID == eraser ? previousItemID : eraser)
        case .switchPrevious:
            selectItem(previousItemID)
        case .showColorPalette, .showInkAttributes, .showContextualPalette:
            model.showsToolPicker = true
        case .ignore, .runSystemShortcut:
            break
        @unknown default:
            break
        }
    }
}

/// Follows single-touch gestures on the canvas without taking part in them: reports each finished
/// touch's path (in page points) so the controller knows what the lasso did.
final class TouchWatcher: UIGestureRecognizer {
    var zoom: CGFloat = 1
    private let onEnd: ([CGPoint], UITouch.TouchType) -> Void
    private var path: [CGPoint] = []
    private var touchType = UITouch.TouchType.direct
    private var tracking = false

    init(onEnd: @escaping ([CGPoint], UITouch.TouchType) -> Void) {
        self.onEnd = onEnd
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let all = event.allTouches?.count ?? touches.count
        guard all == 1, let touch = touches.first else {
            tracking = false  // two fingers: scrolling or zooming
            return
        }
        tracking = true
        touchType = touch.type
        path = [point(touch)]
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard tracking, let touch = touches.first else { return }
        path.append(point(touch))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if tracking, let touch = touches.first {
            path.append(point(touch))
            onEnd(path, touchType)
        }
        tracking = false
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        tracking = false
        state = .failed
    }

    private func point(_ touch: UITouch) -> CGPoint {
        let location = touch.location(in: view)
        return CGPoint(x: location.x / max(zoom, 0.01), y: location.y / max(zoom, 0.01))
    }
}

/// Watches Pencil touches on the page without taking part in any gesture, so finger taps can tell
/// whether the Pencil is writing. It never recognizes, so nothing waits for it.
final class PencilWatcher: UIGestureRecognizer {
    /// How long after the Pencil lifts finger taps still count as a palm (between letters and words).
    static let settleTime: TimeInterval = 0.6
    private let onPencilDown: () -> Void
    /// Told each Pencil touch with its event and phase.
    private let onPencilTouches: (Set<UITouch>, UIEvent?, UITouch.Phase) -> Void
    private var touching = 0
    private var liftedAt: TimeInterval = -.infinity

    init(onPencilDown: @escaping () -> Void,
         onPencilTouches: @escaping (Set<UITouch>, UIEvent?, UITouch.Phase) -> Void = { _, _, _ in }) {
        self.onPencilDown = onPencilDown
        self.onPencilTouches = onPencilTouches
        super.init(target: nil, action: nil)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    /// Whether the Pencil is on the glass, or lifted less than `settleTime` before `time` (a touch timestamp).
    func isWriting(at time: TimeInterval) -> Bool {
        touching > 0 || time - liftedAt < Self.settleTime
    }

    /// Whether the Pencil is on the glass right now.
    var isTouching: Bool { touching > 0 }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touching += touches.count
        onPencilDown()
        onPencilTouches(touches, event, .began)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { onPencilTouches(touches, event, .moved) }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        onPencilTouches(touches, event, .ended)
        lifted(touches)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        onPencilTouches(touches, event, .cancelled)
        lifted(touches)
    }

    private func lifted(_ touches: Set<UITouch>) {
        touching = max(0, touching - touches.count)
        liftedAt = touches.map(\.timestamp).max() ?? ProcessInfo.processInfo.systemUptime
    }

    override func reset() {
        // Fingers can keep the sequence going after the Pencil lifts; its touches are over by now.
        touching = 0
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// Watches finger touches on the page without taking part in any gesture, for the scroll log. Like
/// `PencilWatcher` it never recognizes, never delays or cancels a touch, and nothing waits for it.
final class FingerWatcher: UIGestureRecognizer {
    private let onTouches: (Set<UITouch>, UIEvent?, UITouch.Phase) -> Void
    private let onReset: () -> Void

    init(onTouches: @escaping (Set<UITouch>, UIEvent?, UITouch.Phase) -> Void, onReset: @escaping () -> Void) {
        self.onTouches = onTouches
        self.onReset = onReset
        super.init(target: nil, action: nil)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { onTouches(touches, event, .began) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { onTouches(touches, event, .moved) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { onTouches(touches, event, .ended) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { onTouches(touches, event, .cancelled) }
    override func reset() { onReset() }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// The Insert Space tool as drawn in the tool picker: a slim tool with an up-and-down arrow.
enum InsertSpaceToolImage {
    static let image: UIImage = {
        let size = CGSize(width: 40, height: 116)
        return UIGraphicsImageRenderer(size: size).image { _ in
            let body = UIBezierPath(roundedRect: CGRect(x: 6, y: 10, width: 28, height: 120), cornerRadius: 9)
            UIColor.white.setFill()
            body.fill()
            UIColor.systemGray3.setStroke()
            body.lineWidth = 1
            body.stroke()
            let symbol = UIImage(systemName: "arrow.up.and.down",
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .bold))?
                .withTintColor(.systemBlue, renderingMode: .alwaysOriginal)
            symbol?.draw(in: CGRect(x: 10, y: 22, width: 20, height: 26))
            UIColor.systemBlue.setFill()
            UIBezierPath(rect: CGRect(x: 6, y: 58, width: 28, height: 4)).fill()
        }
    }()
}

/// Tells Insert Space when its layer of moving strokes has finished drawing. (A separate delegate, so the
/// layer's own scrolling never reaches the controller's scroll callbacks.)
final class InkRenderWatcher: NSObject, PKCanvasViewDelegate {
    private let onFinishRendering: () -> Void
    init(onFinishRendering: @escaping () -> Void) { self.onFinishRendering = onFinishRendering }
    func canvasViewDidFinishRendering(_ canvasView: PKCanvasView) { onFinishRendering() }
}

/// The insert-space line and its hint, drawn over the canvas.
final class InsertSpaceGuideView: UIView {
    private let line = UIView()
    private let band = UIView()
    private let hintLabel = UILabel()

    var hint: String? {
        didSet {
            hintLabel.text = hint
            hintLabel.isHidden = hint == nil
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        band.backgroundColor = UIColor.tintColor.withAlphaComponent(0.08)
        line.backgroundColor = .tintColor
        hintLabel.font = .preferredFont(forTextStyle: .footnote)
        hintLabel.textColor = .secondaryLabel
        hintLabel.textAlignment = .center
        hintLabel.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.92)
        hintLabel.layer.cornerRadius = 10
        hintLabel.layer.masksToBounds = true
        hintLabel.isHidden = true
        [band, line, hintLabel].forEach(addSubview)
        hide()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = hintLabel.sizeThatFits(CGSize(width: bounds.width - 40, height: 40))
        let top = safeAreaInsets.top + 12
        hintLabel.frame = CGRect(x: (bounds.width - size.width - 24) / 2, y: top, width: size.width + 24, height: size.height + 12)
    }

    /// `lineY` is where the drag started, `delta` how far it has moved, both in view points.
    func show(lineAt lineY: CGFloat, delta: CGFloat) {
        line.isHidden = false
        band.isHidden = delta == 0
        line.frame = CGRect(x: 0, y: lineY + max(delta, 0) - 1, width: bounds.width, height: 2)
        band.frame = CGRect(x: 0, y: min(lineY, lineY + delta), width: bounds.width, height: abs(delta))
    }

    func hide() {
        line.isHidden = true
        band.isHidden = true
    }
}

/// The page's canvas, with an undo history of its own (as on the Mac) for both PencilKit's strokes and
/// Jet's changes. The default is the window's, which outlives the note without retaining undo targets,
/// so undoing could reach a closed note's freed controller and crash.
private final class InkPageCanvas: PKCanvasView {
    private let history = UndoManager()
    override var undoManager: UndoManager? { history }
    /// iPadOS's own three-finger gestures (double tap undoes, swipes undo and redo) are off on the page:
    /// Jet's three-finger double tap redoes, and both firing at once undid and redid together. Always
    /// off: since iPadOS 16 the system reads this only when focus changes, so it must not depend on focus.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    /// Paste (Command-V, or the system's edit menu) takes copied pictures; copied ink stays PencilKit's.
    var canPastePictures: () -> Bool = { false }
    var pastePictures: () -> Void = {}

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), canPastePictures() { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if canPastePictures() { pastePictures() } else { super.paste(sender) }
    }
}

/// The editor for typed text on the page: plain multiline text laid out like `InkTextLayout` draws
/// it (system font, ruled-line spacing) at the canvas's zoom, with Done and Delete above the keyboard.
/// Typing has its own undo history; the canvas records the finished edit as one change.
final class InkTextEditorView: UITextView {
    var onDone: () -> Void = {}
    var onDelete: () -> Void = {}
    private let typingUndo = UndoManager()
    override var undoManager: UndoManager? { typingUndo }
    /// Off here too, as on the page: Jet's finger taps undo and redo the typing (`handleUndoTap`).
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    init() {
        super.init(frame: .zero, textContainer: nil)
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        isScrollEnabled = false
        autocorrectionType = .default
        layer.borderColor = UIColor.tintColor.withAlphaComponent(0.7).cgColor
        layer.borderWidth = 1
        layer.cornerRadius = 3
        isAccessibilityElement = true
        accessibilityIdentifier = "ink-text-editor"
        accessibilityLabel = "Text on the page"

        let bar = UIToolbar()
        let delete = UIBarButtonItem(title: "Delete", image: UIImage(systemName: "trash"),
                                     primaryAction: UIAction { [weak self] _ in self?.onDelete() })
        delete.tintColor = .systemRed
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.onDone() })
        done.title = "Done"
        bar.items = [delete, .flexibleSpace(), done]
        bar.sizeToFit()
        inputAccessoryView = bar
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The caret only as tall as the type. Each line is a whole ruled line tall with the letters at its
    /// foot (as the page draws them), so the default caret, the full line, would reach up into the line above.
    override func caretRect(for position: UITextPosition) -> CGRect {
        var rect = super.caretRect(for: position)
        guard let font = typingAttributes[.font] as? UIFont, rect.height > font.lineHeight + 1 else { return rect }
        rect.origin.y = rect.maxY - font.lineHeight
        rect.size.height = font.lineHeight
        return rect
    }

    /// Sets the font and line spacing in page points.
    func applyPageStyle() {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = InkText.lineHeight
        style.maximumLineHeight = InkText.lineHeight
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: InkText.fontSize),
            .paragraphStyle: style,
            .foregroundColor: UIColor.label,
        ]
        let selection = selectedRange
        textStorage.setAttributes(attributes, range: NSRange(location: 0, length: textStorage.length))
        typingAttributes = attributes
        selectedRange = selection
    }
}

/// Ruled or squared paper behind the transparent canvas. Lines are a handful of reused layers
/// positioned from the canvas's scroll offset and zoom, so they track the ink exactly and cost nothing.
final class PaperLinesView: UIView {
    private var horizontal: [CALayer] = []
    private var vertical: [CALayer] = []

    func update(style: PaperStyle, zoom: CGFloat, offset: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let step = InkDocument.lineSpacing * zoom
        let color = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        var usedHorizontal = 0
        var usedVertical = 0

        if style != .blank, step > 4 {
            var k = InkCanvasGeometry.firstLineIndex(offset: offset.y, step: step)
            while CGFloat(k) * step - offset.y <= bounds.height, usedHorizontal < 400 {
                let layer = dequeue(&horizontal, at: usedHorizontal)
                layer.backgroundColor = color
                layer.frame = CGRect(x: 0, y: (CGFloat(k) * step - offset.y).rounded(), width: bounds.width, height: 1)
                usedHorizontal += 1
                k += 1
            }
            if style == .grid {
                var j = InkCanvasGeometry.firstLineIndex(offset: offset.x, step: step)
                while CGFloat(j) * step - offset.x <= bounds.width, usedVertical < 400 {
                    let layer = dequeue(&vertical, at: usedVertical)
                    layer.backgroundColor = color
                    layer.frame = CGRect(x: (CGFloat(j) * step - offset.x).rounded(), y: 0, width: 1, height: bounds.height)
                    usedVertical += 1
                    j += 1
                }
            }
        }
        for index in usedHorizontal..<horizontal.count { horizontal[index].isHidden = true }
        for index in usedVertical..<vertical.count { vertical[index].isHidden = true }
    }

    private func dequeue(_ pool: inout [CALayer], at index: Int) -> CALayer {
        if index == pool.count {
            let created = CALayer()
            layer.addSublayer(created)
            pool.append(created)
        }
        pool[index].isHidden = false
        return pool[index]
    }
}

private extension UIResponder {
    private static weak var foundFirstResponder: UIResponder?

    /// The app's current first responder, if any.
    static var currentFirstResponder: UIResponder? {
        foundFirstResponder = nil
        UIApplication.shared.sendAction(#selector(reportFirstResponder), to: nil, from: nil, for: nil)
        return foundFirstResponder
    }

    @objc private func reportFirstResponder() {
        UIResponder.foundFirstResponder = self
    }
}
#endif
