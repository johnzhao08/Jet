import SwiftUI
import PencilKit

/// A handwritten note, or a PDF to write on. On iPad this is a live PencilKit canvas that is ready
/// for the Pencil the moment it appears; on the Mac the same pages are written on with a mouse,
/// trackpad or drawing tablet (`InkCanvas_macOS.swift`) and saved as the same PencilKit strokes.
/// A PDF's ink is kept beside it in a hidden `.Name.pdf.ink`, so the PDF itself never changes.
struct InkNoteView: View {
    let session: VaultSession
    let path: String
    /// Set when this is a PDF: its pages go under the ink.
    let pdf: PDFPages?

    @State private var model: InkNoteModel
    @State private var editorID: UUID?
    @State private var showTools = false
    @State private var imageSource: ImageSource?
    @State private var annotationsNotice: String?
    @State private var pasteNotice: String?
    /// False once the note was closed, so a paste still loading is dropped.
    @State private var isOpen = false
    @AppStorage(InkPickerTool.storageKey) private var storedTools = InkPickerTool.encode(InkPickerTool.defaults)

    init(session: VaultSession, path: String, pdf: PDFPages? = nil) {
        self.session = session
        self.path = path
        self.pdf = pdf
        let notes = pdf == nil ? path : VaultSession.annotationsPath(for: path)
        _model = State(initialValue: InkNoteModel(url: session.url(for: notes), location: session.location(for: notes)))
    }

    var body: some View {
        @Bindable var model = model
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    NoteBanners(editor: model, claimed: { session.claimedRecordIDs }, offers: { session.visibleOffers(for: model) })
                }
            }
            .toolbar {
                #if os(iOS)
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { model.toggleTool(.pan) } label: {
                        Label("Hand", systemImage: "hand.raised")
                            .symbolVariant(model.mode == .pan ? .fill : .none)
                    }
                    .tint(model.mode == .pan ? .accentColor : nil)
                    .accessibilityIdentifier("ink-tool-hand")
                    .help("Drag to move around the page without writing")
                    Button { model.toggleTool(.lasso) } label: {
                        Label("Lasso select", systemImage: "lasso")
                            .symbolVariant(model.mode == .lasso ? .fill : .none)
                    }
                    .tint(model.mode == .lasso ? .accentColor : nil)
                    .help("Select handwriting to move, copy or delete it")
                    if pdf == nil {
                        Button { model.toggleTool(.insertSpace) } label: {
                            Label("Insert space", systemImage: model.mode == .insertSpace
                                  ? "arrow.up.and.down.square.fill" : "arrow.up.and.down.square")
                        }
                        .tint(model.mode == .insertSpace ? .accentColor : nil)
                        .help("Drag down to push everything below a line down and make room, up to close a gap.")
                    }
                    if pdf == nil {
                        Button { model.beginAddingText() } label: {
                            Label("Add Text", systemImage: "character.textbox")
                                .symbolVariant(model.isAddingText ? .fill : .none)
                        }
                        .tint(model.isAddingText ? .accentColor : nil)
                        .accessibilityIdentifier("ink-add-text")
                        .help("Tap the page where the text should go, then type")
                    }
                    Menu {
                        ImageSourceButtons(source: $imageSource)
                        // The system's own button: reading the clipboard from any other asks for permission first.
                        PasteButton(supportedContentTypes: [.image]) { pastePictures($0) }
                    } label: {
                        Label("Insert picture", systemImage: "photo.badge.plus")
                    }
                    .help("Add a photo or picture to the page")
                    Button { model.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    Button { model.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                    Button { model.showsToolPicker.toggle() } label: {
                        Label(model.showsToolPicker ? "Hide tools" : "Show tools",
                              systemImage: model.showsToolPicker ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
                    }
                }
                #else
                InkSurfaceToolbar(model: model, allowsText: pdf == nil)
                #endif
                ToolbarItem(placement: .primaryAction) {
                    InkZoomMenu(model: model)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if let pdf {
                            if model.isFromNewerVersion {
                                // Never export a stand-in empty page: say why, and leave Share Original.
                                Button { annotationsNotice = AnnotationExport.newerVersionMessage } label: {
                                    Label("Share with Annotations…", systemImage: "square.and.arrow.up")
                                }
                            } else {
                                ShareLink(item: AnnotatedPDF(pages: pdf, notes: model.url, root: session.root,
                                                             name: (path as NSString).lastPathComponent),
                                          preview: SharePreview((path as NSString).lastPathComponent)) {
                                    Label("Share with Annotations…", systemImage: "square.and.arrow.up")
                                }
                            }
                            if let data = pdf.sourceData {
                                ShareLink(item: OriginalPDF(data: data, name: (path as NSString).lastPathComponent),
                                          preview: SharePreview((path as NSString).lastPathComponent)) {
                                    Label("Share Original PDF…", systemImage: "doc")
                                }
                            } else {
                                ShareLink(item: session.url(for: path)) {
                                    Label("Share Original…", systemImage: "doc")
                                }
                            }
                        } else {
                            Picker("Paper", selection: $model.paper) {
                                ForEach(PaperStyle.allCases) { style in
                                    Text(style.label).tag(style)
                                }
                            }
                        }
                        #if os(iOS)
                        Divider()
                        Button { showTools = true } label: {
                            Label("Pens & Tools…", systemImage: "pencil.and.list.clipboard")
                        }
                        #endif
                    } label: {
                        Label("Page", systemImage: "ellipsis.circle")
                    }
                    .help(pdf == nil ? "Paper style and pens" : "Share and pens")
                }
            }
            .onAppear {
                model.onWrite = { [session] in session.didWriteFile() }
                #if os(iOS)
                isOpen = true
                model.pastePictures = { pastePictures(UIPasteboard.general.itemProviders) }
                #endif
                editorID = session.editorAppeared(model)
            }
            .onDisappear {
                #if os(iOS)
                isOpen = false
                model.pastePictures = {}  // it holds this view, and so the model
                #endif
                session.editorClosed(editorID)
            }
            .onChange(of: session.contentVersion) { model.reloadIfChangedOnDisk() }
            .alert("Share with Annotations", isPresented: Binding(get: { annotationsNotice != nil },
                                                                  set: { if !$0 { annotationsNotice = nil } })) {
                Button("OK") { annotationsNotice = nil }
            } message: { Text(annotationsNotice ?? "") }
            #if os(iOS)
            .sheet(isPresented: $showTools) { InkToolsView() }
            .imageInsertion($imageSource, session: session) { path, pixels in model.insertImage(path, pixels) }
            .alert("Couldn’t paste a picture", isPresented: Binding(get: { pasteNotice != nil },
                                                                    set: { if !$0 { pasteNotice = nil } })) {
                Button("OK") { pasteNotice = nil }
            } message: { Text(pasteNotice ?? "") }
            #endif
    }

    #if os(iOS)
    /// Saves the copied pictures in `Attachments/` and puts them on the page.
    private func pastePictures(_ copied: [NSItemProvider]) {
        guard model.isEditable else { return }
        let providers = copied.filter {
            !PicturePaste.carriesInk($0.registeredTypeIdentifiers)
                && PicturePaste.pictureType(in: $0.registeredTypeIdentifiers) != nil
        }
        guard !providers.isEmpty else {
            pasteNotice = "Copy a picture first, then paste it here."
            return
        }
        Task { @MainActor in
            for provider in providers {
                let picture = await PicturePaste.load(provider)
                guard isOpen else { return }
                guard let picture, model.isEditable,
                      let path = session.addImage(picture.data, type: picture.type, named: picture.name) else {
                    pasteNotice = "Jet couldn’t read what was copied as a picture."
                    continue
                }
                model.insertImage(path, ImageFiles.pixelSize(of: session.url(for: path)) ?? CGSize(width: 800, height: 600))
            }
        }
    }
    #endif

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        InkCanvasRepresentable(
            model: model,
            root: session.root,
            pdf: pdf,
            generation: model.generation,
            paper: model.paper,
            // The floating tool picker would sit on top of sheets, so it steps aside while one is up.
            showsToolPicker: model.showsToolPicker && imageSource == nil && !showTools,
            tools: InkPickerTool.decode(storedTools),
            zoom: model.currentZoom,
            scrollMemory: pdf == nil ? nil : session.scrollMemory(for: path)
        )
        .ignoresSafeArea(.container, edges: .bottom)
        #else
        // Reading the revision makes this view redraw the page whenever strokes are added or erased.
        let _ = model.revision
        Group {
            if let pdf {
                PDFPagesView(pages: pdf, drawing: model.drawing, images: model.images, root: session.root,
                             generation: model.generation, session: session, place: placePicture, writer: model,
                             scrollMemory: session.scrollMemory(for: path))
            } else {
                InkPagesView(drawing: model.drawing, images: model.images,
                             texts: model.texts.filter { $0.id != model.editingTextID },
                             editorBottom: model.textEditorBottom,
                             root: session.root, paper: model.paper,
                             generation: model.generation, session: session, place: placePicture, writer: model)
            }
        }
        #endif
    }
}

#if os(macOS)
extension InkNoteView {
    /// A picture dropped on the page, at that spot (page points), kept inside the page it landed on.
    private func placePicture(_ path: String, pixelSize: CGSize, at point: CGPoint, within bounds: CGRect) {
        model.addPicture(path, pixelSize: pixelSize, at: point, within: bounds)
        model.saveNow()
    }
}

/// Where a picture dropped on a page goes: the picture's path and pixel size, the page point it was
/// dropped on, and the page area it has to stay inside.
typealias PicturePlacement = (_ path: String, _ pixelSize: CGSize, _ at: CGPoint, _ within: CGRect) -> Void

/// What the writing surface needs to paste a picture: where to save it, how to place it, and the page
/// area a picture at a page point has to stay inside.
struct PicturePasteTarget {
    let session: VaultSession
    let place: PicturePlacement
    let bounds: (CGPoint) -> CGRect

    init?(session: VaultSession?, place: PicturePlacement?, bounds: @escaping (CGPoint) -> CGRect) {
        guard let session, let place else { return nil }
        self.session = session
        self.place = place
        self.bounds = bounds
    }
}
#endif

// MARK: - Rendering (shared)

enum InkRenderer {
    /// The most pixels one rendered bitmap may have (4096 x 4096), and its longest side.
    static let maxBitmapPixels: CGFloat = 4096 * 4096
    static let maxBitmapSide: CGFloat = 8192

    /// `scale`, lowered if `size` at that scale would pass the pixel budget. Normal sizes keep their scale.
    static func budgetedScale(for size: CGSize, scale: CGFloat) -> CGFloat {
        guard scale.isFinite, scale > 0, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return scale }
        var result = scale
        let area = size.width * size.height * scale * scale
        if area > maxBitmapPixels { result = scale * (maxBitmapPixels / area).squareRoot() }
        let side = max(size.width, size.height) * result
        if side > maxBitmapSide { result *= maxBitmapSide / side }
        return result
    }

    /// Renders part of a drawing with ink colours adapted to light or dark mode, the way the canvas shows them.
    static func image(_ drawing: PKDrawing, rect: CGRect, scale requested: CGFloat, dark: Bool) -> PlatformImage {
        let scale = budgetedScale(for: rect.size, scale: requested)
        var result = PlatformImage()
        #if os(macOS)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
        appearance.performAsCurrentDrawingAppearance {
            result = drawing.image(from: rect, scale: scale)
        }
        #else
        UITraitCollection(userInterfaceStyle: dark ? .dark : .light).performAsCurrent {
            result = drawing.image(from: rect, scale: scale)
        }
        #endif
        return result
    }

    /// The page area `rect` with its pictures under the ink, as a bitmap `scale` pixels per point.
    /// `background` fills it first (nil leaves it transparent).
    static func compose(_ drawing: PKDrawing, images: [InkImage], texts: [InkText] = [], root: URL, rect: CGRect,
                        scale requested: CGFloat, dark: Bool, background: CGColor? = nil) -> CGImage? {
        let scale = budgetedScale(for: rect.size, scale: requested)
        guard scale.isFinite, scale > 0, rect.minX.isFinite, rect.minY.isFinite,
              let pixelWidth = Int(exactly: (rect.width * scale).rounded()),
              let pixelHeight = Int(exactly: (rect.height * scale).rounded()),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: max(1, pixelWidth), height: max(1, pixelHeight), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let width = context.width, height = context.height
        context.interpolationQuality = .high
        if let background {
            context.setFillColor(background)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        // Page coordinates: origin at the top left of `rect`, y down.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        func draw(_ image: CGImage, in frame: CGRect) {
            context.saveGState()
            context.translateBy(x: frame.minX, y: frame.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: frame.size))
            context.restoreGState()
        }
        for image in images where image.frame.intersects(rect) {
            let pixels = min(4096, max(64, max(image.frame.width, image.frame.height) * scale))
            if let url = try? root.vaultFile(image.path, allowInternalSymlinks: true),
               let picture = ImageFiles.cgImage(at: url, maxPixels: Int(pixels)) {
                let frame = image.frame
                let fill = max(frame.width / CGFloat(picture.width), frame.height / CGFloat(picture.height))
                let size = CGSize(width: CGFloat(picture.width) * fill, height: CGFloat(picture.height) * fill)
                context.saveGState()
                context.clip(to: frame)
                draw(picture, in: CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                                         width: size.width, height: size.height))
                context.restoreGState()
            }
        }
        // Typed text over the pictures, under the ink, so handwriting can mark it up.
        for text in texts where text.frame.intersects(rect) {
            InkTextLayout.draw(text, in: context, color: InkTextLayout.color(dark: dark))
        }
        if !drawing.strokes.isEmpty, drawing.bounds.intersects(rect), let ink = cgImage(InkRenderer.image(drawing, rect: rect, scale: scale, dark: dark)) {
            // Keep PencilKit's pixel scale when the requested area ends on a partial pixel.
            context.clip(to: rect)
            draw(ink, in: CGRect(x: rect.minX, y: rect.minY, width: CGFloat(ink.width) / scale, height: CGFloat(ink.height) / scale))
        }
        return context.makeImage()
    }

    /// Ink as black on white, for text recognition only, drawn without PencilKit. PencilKit's images live
    /// in GPU memory, which crashed the app when it was taken away while the background index was reading it.
    static func cpuRecognitionImage(_ drawing: PKDrawing, rect: CGRect, scale requested: CGFloat) -> CGImage? {
        let scale = budgetedScale(for: rect.size, scale: requested)
        guard scale.isFinite, scale > 0, rect.minX.isFinite, rect.minY.isFinite,
              let pixelWidth = Int(exactly: (rect.width * scale).rounded()),
              let pixelHeight = Int(exactly: (rect.height * scale).rounded()),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: max(1, pixelWidth), height: max(1, pixelHeight), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        context.setLineCap(.round)
        // Highlighter goes underneath in grey, so it never blots out the writing it marks.
        let visible = drawing.strokes.filter { $0.renderBounds.intersects(rect) }
        for highlighter in [true, false] {
            context.setStrokeColor(CGColor(gray: highlighter ? 0.6 : 0, alpha: 1))
            for stroke in visible where (stroke.ink.inkType == .marker) == highlighter {
                context.saveGState()
                // Everything below is in the stroke's own coordinates, so its transform stretches ink, nib and mask alike.
                context.concatenate(stroke.transform)
                // The mask is what the pixel eraser left.
                if let mask = stroke.mask {
                    #if os(macOS)
                    let evenOdd = mask.windingRule == .evenOdd
                    #else
                    let evenOdd = mask.usesEvenOddFillRule
                    #endif
                    context.addPath(mask.cgPath)
                    context.clip(using: evenOdd ? .evenOdd : .winding)
                }
                // The fountain pen's nib is drawn flat (4 to 1, near PencilKit's) and turned to the pen's azimuth.
                // Other inks get a round nib the size of the point's thinner side: PencilKit doesn't turn their
                // points the same way, and thinner ink can't close the gaps recognition needs.
                let flat = stroke.ink.inkType == .fountainPen
                var previous: CGPoint?
                for point in stroke.path.interpolatedPoints(by: .parametricStep(0.25)) {
                    context.move(to: previous ?? point.location)
                    context.addLine(to: point.location)
                    // A width 1 line through a turned, stretched pen leaves the nib's oval. The path stays put.
                    context.saveGState()
                    let nib: CGSize
                    if flat {
                        context.rotate(by: point.azimuth)
                        nib = CGSize(width: point.size.width, height: min(point.size.height, point.size.width / 4))
                    } else {
                        let side = min(point.size.width, point.size.height)
                        nib = CGSize(width: side, height: side)
                    }
                    context.scaleBy(x: max(nib.width, 0.1), y: max(nib.height, 0.1))
                    context.setLineWidth(1)
                    context.strokePath()
                    context.restoreGState()
                    previous = point.location
                }
                context.restoreGState()
            }
        }
        return context.makeImage()
    }

    /// A number that changes when the typed text touching `rect` changes.
    static func signature(of texts: [InkText], in rect: CGRect) -> Int {
        var hasher = Hasher()
        for text in texts where text.frame.intersects(rect) {
            hasher.combine(text.id)
            hasher.combine(text.text)
            hasher.combine(text.x)
            hasher.combine(text.y)
            hasher.combine(text.width)
        }
        return hasher.finalize()
    }

    /// A number that changes when the strokes touching `rect` change (one added, erased or replaced), so a
    /// tile or page is redrawn only when its own ink did.
    static func signature(of drawing: PKDrawing, in rect: CGRect) -> Int {
        var hasher = Hasher()
        for stroke in drawing.strokes where stroke.renderBounds.intersects(rect) {
            hasher.combine(stroke.path.creationDate.timeIntervalSinceReferenceDate)
            hasher.combine(stroke.path.count)
        }
        return hasher.finalize()
    }

    /// A number that changes when the pictures touching `rect` change (one added, moved, resized or removed).
    static func signature(of images: [InkImage], in rect: CGRect) -> Int {
        var hasher = Hasher()
        for image in images where image.frame.intersects(rect) {
            hasher.combine(image.id)
            hasher.combine(image.path)
            hasher.combine(image.x)
            hasher.combine(image.y)
            hasher.combine(image.width)
            hasher.combine(image.height)
        }
        return hasher.finalize()
    }

    static func cgImage(_ image: PlatformImage) -> CGImage? {
        #if os(macOS)
        var proposed = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
        #else
        return image.cgImage
        #endif
    }

    static func platformImage(_ image: CGImage, scale: CGFloat) -> PlatformImage {
        #if os(macOS)
        NSImage(cgImage: image, size: CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale))
        #else
        UIImage(cgImage: image, scale: scale, orientation: .up)
        #endif
    }
}

struct PaperLines: View {
    let paper: PaperStyle
    let spacing: CGFloat

    var body: some View {
        Canvas { context, size in
            guard paper != .blank, spacing > 4 else { return }
            var path = Path()
            var y = spacing
            while y <= size.height + 0.5 {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += spacing
            }
            if paper == .grid {
                var x = spacing
                while x < size.width {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    x += spacing
                }
            }
            context.stroke(path, with: .color(.secondary.opacity(0.28)), lineWidth: 1)
        }
    }
}

/// The whole page, rendered lazily in square tiles so long notes stay cheap.
struct InkPagesView: View {
    let drawing: PKDrawing
    var images: [InkImage] = []
    var texts: [InkText] = []
    /// The bottom of an open text editor (page points), which the page grows to fit.
    var editorBottom: CGFloat?
    var root: URL = URL(fileURLWithPath: "/")
    let paper: PaperStyle
    let generation: Int
    #if os(macOS)
    var session: VaultSession?
    var place: PicturePlacement?
    /// The note being written on; the page takes its pen, mouse and tablet input.
    var writer: InkNoteModel?
    #endif

    @Environment(\.colorScheme) private var colorScheme
    private let tile = InkDocument.pageWidth
    /// The most tile columns and rows one page lays out.
    static let maxColumns = 32
    static let maxRows = 2048

    private var zoomModel: InkNoteModel? {
        #if os(macOS)
        writer
        #else
        nil
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            let fit = max(geometry.size.width / InkDocument.pageWidth, 0.01)
            // The note's zoom (see `InkNoteModel.zoom(fitting:)`): a wider window keeps it and shows more page.
            let scale = zoomModel?.zoom(fitting: fit) ?? fit
            let content = texts.reduce(images.reduce(drawing.bounds) { $0.union($1.frame) }) { $0.union($1.frame) }
            let bottom = max(content.isNull ? 0 : content.maxY, editorBottom ?? 0)
            let inkBottom = bottom > 0 ? bottom + 200 : 0
            let pageHeight = max(inkBottom, geometry.size.height / scale)
            let count = min(Self.maxRows, InkDocument.pageCount(through: pageHeight, pageHeight: tile)
                ?? InkDocument.pageCount(through: geometry.size.height / scale, pageHeight: tile) ?? 1)
            // The page extends sideways to fill the window, and to whatever is already written there.
            let visibleWidth = max(InkDocument.pageWidth, geometry.size.width / scale)
            let contentWidth = max(visibleWidth, content.isNull ? 0 : content.maxX)
            let contentColumns = InkDocument.pageCount(through: contentWidth, pageHeight: tile)
            let wanted = contentColumns ?? InkDocument.pageCount(through: visibleWidth, pageHeight: tile) ?? 1
            // Far-flung elements must not make millions of tiles: the page stops at a fixed number of each.
            let columns = min(wanted, Self.maxColumns)
            let pageWidth = wanted > columns ? CGFloat(columns) * tile : (contentColumns == nil ? visibleWidth : contentWidth)
            let width = pageWidth * scale
            #if os(macOS)
            let shown = images.filter { $0.id != writer?.movingImageID }
            #else
            let shown = images
            #endif
            ScrollView(width > geometry.size.width + 0.5 ? [.vertical, .horizontal] : .vertical) {
                ZStack(alignment: .topLeading) {
                    // Square tiles of a fixed size on the page, so zooming or a wider window only adds
                    // columns on the right; a tile's drawing is never stretched to a new shape.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(0..<count, id: \.self) { row in
                            LazyHStack(spacing: 0) {
                                ForEach(0..<columns, id: \.self) { column in
                                    let rect = CGRect(x: CGFloat(column) * tile, y: CGFloat(row) * tile,
                                                      width: tile, height: tile)
                                    InkTile(
                                        drawing: drawing,
                                        images: shown,
                                        texts: texts,
                                        root: root,
                                        rect: rect,
                                        dark: colorScheme == .dark,
                                        generation: generation,
                                        inkKey: InkRenderer.signature(of: drawing, in: rect),
                                        textKey: InkRenderer.signature(of: texts, in: rect)
                                    )
                                    .frame(width: tile * scale, height: tile * scale)
                                }
                            }
                            .frame(width: width, height: tile * scale, alignment: .leading)
                            .clipped()
                            .background(PaperLines(paper: paper, spacing: InkDocument.lineSpacing * scale))
                        }
                    }
                    #if os(macOS)
                    if let writer {
                        InkSurface(writer: writer, scale: scale, origin: .zero, dark: colorScheme == .dark,
                                   paste: PicturePasteTarget(session: session, place: place, bounds: { _ in
                                       CGRect(x: 0, y: 0, width: pageWidth, height: .infinity)
                                   }))
                            .frame(width: width, height: CGFloat(count) * tile * scale)
                    }
                    #endif
                }
                #if os(macOS)
                .modifier(PictureDropTarget(session: session, place: place, origin: .zero, scale: scale,
                                            bounds: { _ in CGRect(x: 0, y: 0, width: pageWidth, height: .infinity) }))
                .background { PageScrollBar() }
                #endif
            }
            #if os(macOS)
            .scrollIndicators(.never, axes: .vertical)
            #endif
            .onAppear { if geometry.size.width > 0 { zoomModel?.viewFits(fit) } }
            .onChange(of: fit) { _, fit in zoomModel?.viewFits(fit) }
        }
    }
}

private struct InkTile: View {
    let drawing: PKDrawing
    let images: [InkImage]
    let texts: [InkText]
    let root: URL
    let rect: CGRect
    let dark: Bool
    let generation: Int
    /// Changes when the ink on this tile does (see `InkRenderer.signature`).
    let inkKey: Int
    /// Changes when the typed text on this tile does.
    let textKey: Int
    @State private var image: PlatformImage?

    var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image).resizable()
            } else {
                Color.clear
            }
        }
        .task(id: "\(rect.debugDescription)-\(generation)-\(dark)-\(inkKey)-\(textKey)-\(InkRenderer.signature(of: images, in: rect))") {
            let hasImages = images.contains { $0.frame.intersects(rect) } || texts.contains { $0.frame.intersects(rect) }
            if hasImages {
                image = InkRenderer.compose(drawing, images: images, texts: texts, root: root, rect: rect, scale: 2, dark: dark)
                    .map { InkRenderer.platformImage($0, scale: 2) }
            } else {
                image = drawing.bounds.intersects(rect)
                    ? InkRenderer.image(drawing, rect: rect, scale: 2, dark: dark)
                    : nil
            }
        }
    }
}

/// A PDF with its annotations (the Mac): each page rendered with its ink, lazily, with the writing surface over it.
struct PDFPagesView: View {
    let pages: PDFPages
    let drawing: PKDrawing
    let images: [InkImage]
    let root: URL
    let generation: Int
    #if os(macOS)
    var session: VaultSession?
    var place: PicturePlacement?
    /// The PDF's ink; the pages take its pen, mouse and tablet input.
    var writer: InkNoteModel?
    /// Where this PDF was last scrolled to, put back when it opens.
    var scrollMemory: PDFScrollMemory?
    @State private var search = PDFSearch()
    @State private var finding = false
    @State private var query = ""
    @State private var focusRequest = 0

    private func showFind() {
        if !finding {
            finding = true
            updateSearch()
        }
        focusRequest += 1
    }

    private func closeFind() {
        finding = false
        search.clear()
    }
    #endif

    private var zoomModel: InkNoteModel? {
        #if os(macOS)
        writer
        #else
        nil
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if finding, pages.url != nil {
                PDFFindBar(query: Binding(get: { query }, set: { value in
                    guard query != value else { return }
                    query = value
                    updateSearch()
                }), focusRequest: focusRequest, search: search, close: closeFind)
            }
            #endif
            pageViewport
        }
        #if os(macOS)
        .focusedSceneValue(\.findTarget, pages.url == nil ? nil : .pdf(show: showFind, search: search))
        .onExitCommand(perform: finding ? closeFind : nil)
        .onAppear { updateSearch() }
        .onDisappear { search.clear() }
        #endif
    }

    private var pageViewport: some View {
        GeometryReader { geometry in
            let fit = max((geometry.size.width - 32) / InkDocument.pageWidth, 0.01)
            let scale = zoomModel?.zoom(fitting: fit) ?? fit
            let wide = InkDocument.pageWidth * scale + 32 > geometry.size.width + 0.5
            #if os(macOS)
            let shown = images.filter { $0.id != writer?.movingImageID }
            #else
            let shown = images
            #endif
            ScrollView(wide ? [.vertical, .horizontal] : .vertical) {
                ZStack(alignment: .topLeading) {
                    LazyVStack(spacing: PDFPages.gap * scale) {
                        ForEach(pages.frames.indices, id: \.self) { index in
                            PDFPageTile(pages: pages, index: index, drawing: drawing, images: shown, root: root,
                                        generation: generation,
                                        inkKey: InkRenderer.signature(of: drawing, in: pages.frames[index]))
                                .id(pages.frames[index].debugDescription)
                                .frame(width: pages.frames[index].width * scale, height: pages.frames[index].height * scale)
                                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                                #if os(macOS)
                                .overlay {
                                    if finding, let matches = search.results.byPage[index] {
                                        highlights(matches, on: pages.frames[index], scale: scale)
                                    }
                                }
                                #endif
                        }
                    }
                    #if os(macOS)
                    if let writer {
                        // Spans the pages and the gaps between them; the first page starts one gap down the page.
                        InkSurface(writer: writer, scale: scale, origin: CGPoint(x: 0, y: PDFPages.gap),
                                   dark: false, pdfPages: pages,
                                   findRect: search.results.current, findRequest: search.revealRequest,
                                   closeFind: finding ? closeFind : nil,
                                   paste: PicturePasteTarget(session: session, place: place, bounds: pageFrame))
                            .frame(width: InkDocument.pageWidth * scale, height: (pages.height - 2 * PDFPages.gap) * scale)
                    }
                    #endif
                }
                #if os(macOS)
                .modifier(PictureDropTarget(session: session, place: place, origin: CGPoint(x: 0, y: PDFPages.gap),
                                            scale: scale, bounds: pageFrame))
                #endif
                #if os(macOS)
                .background { if let scrollMemory { PDFScrollRestorer(memory: scrollMemory, scale: scale, contentHeight: pages.height * scale) } }
                .background { PageScrollBar(pages: pages, scale: scale) }
                #endif
                .padding(.vertical, PDFPages.gap * scale)
                .padding(.horizontal, 16)
                .frame(minWidth: geometry.size.width)
            }
            #if os(macOS)
            .scrollIndicators(.never, axes: .vertical)
            #endif
            .accessibilityIdentifier("pdf-scroll-area")
            .background(Color.gray.opacity(0.18))
            .onAppear { if geometry.size.width > 0 { zoomModel?.viewFits(fit) } }
            .onChange(of: fit) { _, fit in zoomModel?.viewFits(fit) }
        }
    }

    #if os(macOS)
    /// The PDF page at, or nearest to, a page point.
    private func pageFrame(at point: CGPoint) -> CGRect {
        pages.frame(nearest: point.y) ?? CGRect(x: 0, y: 0, width: InkDocument.pageWidth, height: pages.height)
    }

    private func updateSearch() {
        if finding { search.start(query, in: pages) }
    }

    private func highlights(_ matches: PDFSearchResults.PageMatches, on frame: CGRect, scale: CGFloat) -> some View {
        let selected = search.results.index
        return Canvas { context, _ in
            for (index, match) in matches.rects.enumerated() {
                let current = matches.firstIndex + index == selected
                let color = current ? Color.orange.opacity(0.55) : Color.yellow.opacity(0.38)
                for rect in match {
                    let local = rect.offsetBy(dx: -frame.minX, dy: -frame.minY)
                        .applying(CGAffineTransform(scaleX: scale, y: scale))
                    context.fill(Path(local), with: .color(color))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif
}

#if os(macOS)
/// Scrolls a PDF back to where it was last left, and remembers where it is scrolled to. Sits inside the
/// scroll view's content so it can find the scroll view.
private struct PDFScrollRestorer: NSViewRepresentable {
    let memory: PDFScrollMemory
    let scale: CGFloat
    /// The height the scrolled content will have once laid out, in view points.
    let contentHeight: CGFloat

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.memory = memory
        anchor.scale = scale
        anchor.contentHeight = contentHeight
        anchor.attach()
        anchor.restoreIfReady()
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) { anchor.stop() }

    final class Anchor: NSView {
        var memory: PDFScrollMemory?
        var scale: CGFloat = 1
        var contentHeight: CGFloat = 0
        private weak var scrollView: NSScrollView?
        private var stopped = false
        /// Where to scroll to (page points), taken when the view first has a memory.
        private var target: CGFloat?
        /// Set once the PDF is back where it was, or the person scrolled first. Nothing is saved before.
        private var settled = false
        /// True while this view's own scroll is moving the clip view.
        private var restoring = false
        /// The scroll position (view points from the top) last seen, so a bounds change that moved nothing isn't a scroll.
        private var lastTop: CGFloat = 0
        /// The clip view's and document's sizes when last looked at: a move while they change is layout, not scrolling.
        private var lastSizes: [CGSize] = []

        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); attach(); restoreIfReady() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach(); restoreIfReady() }
        override func layout() { super.layout(); attach(); restoreIfReady() }

        /// Finds the scroll view (when this view has one) and starts watching it.
        func attach() {
            guard scrollView == nil, !stopped, window != nil, let scrollView = enclosingScrollView else { return }
            self.scrollView = scrollView
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            clip.documentView?.postsFrameChangedNotifications = true
            noteGeometry(of: clip)
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(laidOut), name: NSView.frameDidChangeNotification, object: clip.documentView)
            // A trackpad or scroller drag is the person scrolling, even while the pages are still resizing.
            center.addObserver(self, selector: #selector(userScrolls), name: NSScrollView.willStartLiveScrollNotification,
                               object: scrollView)
            center.addObserver(self, selector: #selector(userScrolled), name: NSScrollView.didEndLiveScrollNotification,
                               object: scrollView)
        }

        /// Where a drag ended is saved, even if the pages were still resizing while it ran.
        @objc private func userScrolled() {
            guard settled, let clip = scrollView?.contentView else { return }
            noteGeometry(of: clip)
            save()
        }

        @objc private func userScrolls() {
            guard !restoring else { return }
            settled = true
        }

        /// Remembers where the clip view is and how big it and its document are.
        private func noteGeometry(of clip: NSClipView) {
            lastTop = top(of: clip)
            lastSizes = [clip.bounds.size, clip.documentView?.bounds.size ?? .zero]
        }

        private func top(of clip: NSClipView) -> CGFloat {
            guard let document = clip.documentView else { return 0 }
            return document.isFlipped ? clip.bounds.minY : document.bounds.height - clip.bounds.maxY
        }

        /// Scrolls once the pages are laid out far enough to reach the saved place.
        func restoreIfReady() {
            guard !settled, !stopped, let scrollView, let document = scrollView.contentView.documentView, let memory else { return }
            let clip = scrollView.contentView
            let wanted = target ?? memory.offset
            target = wanted
            let y = min(wanted * scale, max(0, contentHeight - clip.bounds.height))
            if y <= 1 { settled = true; return }
            guard document.bounds.height >= y + clip.bounds.height - 1 else { return }
            restoring = true
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: document.isFlipped ? y : document.bounds.height - clip.bounds.height - y))
            scrollView.reflectScrolledClipView(clip)
            restoring = false
            noteGeometry(of: clip)
            settled = true
        }

        @objc private func laidOut() {
            if let clip = scrollView?.contentView { noteGeometry(of: clip) }
            restoreIfReady()
        }

        /// Any move this view didn't make is the person scrolling (or the view being resized): the restore
        /// gives way to it, and from then on the position is saved.
        @objc private func scrolled() {
            guard !restoring, let clip = scrollView?.contentView else { return }
            let sizes = [clip.bounds.size, clip.documentView?.bounds.size ?? .zero]
            guard sizes == lastSizes else { noteGeometry(of: clip); return }
            guard abs(top(of: clip) - lastTop) > 0.5 else { return }
            lastTop = top(of: clip)
            settled = true
            save()
        }

        private func save() {
            guard settled, let clip = scrollView?.contentView, scale > 0 else { return }
            memory?.save(top(of: clip) / scale)
        }

        func stop() {
            save()
            stopped = true
            NotificationCenter.default.removeObserver(self)
            scrollView = nil
            memory = nil
        }
    }
}
#endif

private struct PDFPageTile: View {
    let pages: PDFPages
    let index: Int
    let drawing: PKDrawing
    let images: [InkImage]
    let root: URL
    let generation: Int
    /// Changes when the ink on this page does (see `InkRenderer.signature`).
    let inkKey: Int
    @State private var image: CGImage?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let pixels = (geometry.size.width * displayScale).rounded()
            Color.white
                .overlay(alignment: .topLeading) {
                    if let image {
                        // The last raster row can include padding. Clip it outside the page.
                        Image(decorative: image, scale: displayScale).resizable()
                            .frame(width: geometry.size.width,
                                   height: geometry.size.width * CGFloat(image.height) / CGFloat(image.width))
                    }
                }
                .clipped()
                .task(id: "\(generation)-\(pixels)-\(InkRenderer.signature(of: images, in: pages.frames[index]))-\(inkKey)") {
                    guard pixels > 0 else { return }
                    image = pages.render(index, drawing: drawing, images: images, root: root, scale: pixels / pages.frames[index].width)
                }
        }
    }
}

#if os(macOS)
/// Makes the page take dropped pictures, turning the drop point into page points.
private struct PictureDropTarget: ViewModifier {
    let session: VaultSession?
    let place: PicturePlacement?
    /// The dropped-on view's top-left corner in page points, and view points per page point.
    let origin: CGPoint
    let scale: CGFloat
    /// The page area a picture dropped at a page point has to stay inside.
    let bounds: (CGPoint) -> CGRect

    func body(content: Content) -> some View {
        if let session, let place {
            content.onDrop(of: FileDrop.acceptedTypes, delegate: PictureDrop(session: session) { path, pixels, at in
                let point = CGPoint(x: origin.x + at.x / scale, y: origin.y + at.y / scale)
                place(path, pixels, point, bounds(point))
            })
        } else {
            content
        }
    }
}
#endif

/// Whether a PDF's annotation file can be drawn into a shared copy: an empty or missing file is a PDF
/// with no annotations, but a file this Jet can't fully read is never replaced by an empty page.
enum AnnotationExport {
    case document(InkDocument)
    case newerVersion
    case unreadable

    static let newerVersionMessage = "These annotations were made by a newer version of Jet and can’t be exported. Share Original still works."
    static let unreadableMessage = "These annotations couldn’t be fully read, so they can’t be exported. Share Original still works."

    static func evaluate(_ data: Data) -> AnnotationExport {
        if data.isEmpty { return .document(InkDocument()) }
        if let document = InkDocument.decode(data) {
            // Drawing bytes that PencilKit can't decode would export as a blank page.
            return document.decodedDrawing == nil ? .unreadable : .document(document)
        }
        if InkDocument.decodeRecoveringElements(data)?.isNewerVersion == true { return .newerVersion }
        return .unreadable
    }

    /// Only a missing annotation file means "no annotations"; any other read failure is unreadable.
    static func evaluate(contentsOf url: URL) -> AnnotationExport {
        do {
            return evaluate(try Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .document(InkDocument())
        } catch {
            return .unreadable
        }
    }
}

/// A PDF with its annotations drawn in, made when it's shared.
struct AnnotatedPDF: Transferable {
    let pages: PDFPages
    let notes: URL
    let root: URL
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .pdf) { item in
            let document: InkDocument
            switch AnnotationExport.evaluate(contentsOf: item.notes) {
            case .document(let found): document = found
            case .newerVersion: throw JetError(AnnotationExport.newerVersionMessage)
            case .unreadable: throw JetError(AnnotationExport.unreadableMessage)
            }
            guard let data = item.pages.annotatedPDF(drawing: document.pkDrawing, images: document.images ?? [], root: item.root)
            else { throw CocoaError(.fileWriteUnknown) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let base = (item.name as NSString).deletingPathExtension
            let url = folder.appendingPathComponent("\(base) (annotated).pdf")
            try data.write(to: url)
            return SentTransferredFile(url)
        }
    }
}

private struct OriginalPDF: Transferable {
    let data: Data
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { $0.data }
            .suggestedFileName { $0.name }
    }
}
