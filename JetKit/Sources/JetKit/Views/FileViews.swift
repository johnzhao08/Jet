import SwiftUI
import QuickLook
import UniformTypeIdentifiers

/// Text files that aren't Markdown (.txt, .csv, .json, code…): edited as they are, saved like notes.
struct PlainTextView: View {
    let session: VaultSession
    let path: String

    @State private var model: MarkdownNoteModel
    @State private var editorID: UUID?

    init(session: VaultSession, path: String) {
        self.session = session
        self.path = path
        _model = State(initialValue: MarkdownNoteModel(url: session.url(for: path), location: session.location(for: path)))
    }

    var body: some View {
        @Bindable var model = model
        TextEditor(text: $model.text)
            .disabled(!model.isEditable)
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if model.isReadOnly { NoteReadOnlyBanner() }
                    NoteBanners(editor: model, claimed: { session.claimedRecordIDs }, offers: { session.visibleOffers(for: model) })
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: session.url(for: path)) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .onAppear {
                model.onWrite = { session.didWriteFile() }
                editorID = session.editorAppeared(model)
            }
            .onDisappear {
                session.editorClosed(editorID)
            }
            .onChange(of: session.contentVersion) { model.reloadIfChangedOnDisk() }
    }
}

/// A note's unsaved edit as a file, for Save a Copy.
struct NoteCopyDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// The recovery banner's choice of offer and its buttons, kept together so both always act on the offer shown.
enum RecoveryOfferActions {
    enum Action { case restore, discard }

    /// The offer the banner shows from the visible (unclaimed) list.
    static func displayed(_ offers: [RecoveryOffer]) -> RecoveryOffer? { offers.first }

    /// What the banner's Restore and Discard buttons do: act on the displayed offer only.
    @MainActor
    static func perform(_ action: Action, on offers: [RecoveryOffer], editor: any NoteEditor, claimed: Set<UUID>) {
        guard let offer = displayed(offers) else { return }
        switch action {
        case .restore: editor.restoreRecovery(offer: offer.id, claimed: claimed)
        case .discard: editor.discardRecovery(offer: offer.id, claimed: claimed)
        }
    }
}

/// What a note shows when its last save failed, its file is gone, or earlier unsaved edits were found.
struct NoteBanners<Editor: NoteEditor>: View {
    let editor: Editor
    let claimed: () -> Set<UUID>
    let offers: () -> [RecoveryOffer]
    @State private var copying = false
    /// The bytes being exported, taken when Save a Copy is pressed (not on every redraw).
    @State private var exported = Data()
    @State private var copyFailed = false

    var body: some View {
        VStack(spacing: 0) {
            if let problem = editor.problem { problemBanner(problem) }
            if copyFailed { copyFailedBanner }
            let offers = offers()
            if !offers.isEmpty { offerBanner(offers) }
        }
        .fileExporter(isPresented: $copying, document: NoteCopyDocument(data: exported),
                      contentType: .data, defaultFilename: editor.url.lastPathComponent) { result in
            if case .success = result { editor.discardChanges(ifStill: exported) }
            exported = Data()
        }
    }

    private func saveCopy() {
        guard let data = editor.copyData else {
            copyFailed = true
            return
        }
        copyFailed = false
        exported = data
        copying = true
    }

    private var copyFailedBanner: some View {
        HStack(spacing: 8) {
            Label("Jet couldn’t prepare a copy of this note. Your changes are still here.", systemImage: "exclamationmark.triangle")
                .font(.callout)
            Spacer(minLength: 8)
            Button("Dismiss") { copyFailed = false }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    /// The banner text. A gone note with nothing unsaved says so instead of claiming changes are kept.
    static func problemText(_ problem: SaveProblem, hasUnsavedEdit: Bool) -> String {
        if problem.isGone, !hasUnsavedEdit { return "This note was moved or deleted. No unsaved changes." }
        let safety = problem.backedUp ? "Your changes are kept." : "Your changes are only in memory and are not backed up."
        let headline = problem.isGone ? "This note was moved or deleted." : "Jet couldn’t save this note."
        return "\(headline) \(safety) \(problem.isGone ? "" : problem.message)"
    }

    private func problemBanner(_ problem: SaveProblem) -> some View {
        let hasEdit = editor.hasUnsavedChanges
        return HStack(spacing: 8) {
            Label(Self.problemText(problem, hasUnsavedEdit: hasEdit), systemImage: "exclamationmark.triangle")
                .font(.callout)
            Spacer(minLength: 8)
            if problem.isGone {
                Button("Recreate") { editor.saveNow(allowCreate: true) }
            } else {
                Button("Retry") { editor.saveNow(allowCreate: false) }
            }
            Button("Save a Copy…") { saveCopy() }
            if hasEdit { Button("Discard", role: .destructive) { editor.discardChanges() } }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private func offerBanner(_ offers: [RecoveryOffer]) -> some View {
        let offer = RecoveryOfferActions.displayed(offers)!
        let more = offers.count > 1 ? " (1 of \(offers.count))" : ""
        return HStack(spacing: 8) {
            Label("Unsaved changes from \(offer.date.formatted(date: .abbreviated, time: .shortened)) were recovered\(more)",
                  systemImage: "arrow.counterclockwise")
                .font(.callout)
            Spacer(minLength: 8)
            Button("Restore") { RecoveryOfferActions.perform(.restore, on: offers, editor: editor, claimed: claimed()) }
                .accessibilityIdentifier("recovery-restore")
            Button("Discard", role: .destructive) { RecoveryOfferActions.perform(.discard, on: offers, editor: editor, claimed: claimed()) }
                .accessibilityIdentifier("recovery-discard")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }
}

/// Whether to tell the user that composed (Chinese, Japanese) text was kept at the end of the note after
/// the note changed underneath it. It never blocks typing: dismissing, or the user's next edit, clears it.
/// An external reload of the note does not clear it.
struct CompositionConflictNotice: Equatable {
    static let message = "This note changed while you were typing. What you typed was kept at the end of the note."
    private(set) var isShown = false

    /// The notice is only true when the composed text was appended to a different note: if the merge
    /// just took the external text, nothing was kept.
    static func shouldRaise(_ merged: CompositionMerge.Result, external: String) -> Bool {
        merged.conflicted && merged.text != external
    }

    mutating func conflicted() { isShown = true }

    mutating func dismiss() { isShown = false }

    /// The user typed or edited the note themselves.
    mutating func userEdited() { dismiss() }
}

/// Reading-mode edits change the note directly, bypassing the editor, so they report themselves.
extension MarkdownNoteModel {
    /// Flips a task checkbox and reports it when the note really changed.
    func toggleTask(atLine line: Int, onUserEdit: () -> Void) {
        let before = text
        toggleTask(atLine: line)
        if text != before { onUserEdit() }
    }

    /// Appends a picture's embed at the end of the note and reports it when the note really changed.
    func appendEmbed(_ embed: String, onUserEdit: () -> Void) {
        let before = text
        text = TextInsertion.appending(embed, to: text)
        if text != before { onUserEdit() }
    }
}

struct CompositionConflictBanner: View {
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label(CompositionConflictNotice.message, systemImage: "info.circle")
                .font(.callout)
            Spacer(minLength: 8)
            Button("Dismiss", action: dismiss)
        }
        .onAppear { AccessibilityNotification.Announcement(CompositionConflictNotice.message).post() }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }
}

struct NoteReadOnlyBanner: View {
    static let message = "This note couldn’t be fully read, or was made by a newer version of Jet. Editing is disabled to protect it."

    var body: some View {
        Label(Self.message, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
    }
}

#if os(iOS)
/// Quick Look, for pictures, Office and iWork documents, audio, video, web pages, 3D models and more.
struct FilePreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            controller.reloadData()
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
#else
import Quartz

/// Quick Look, for pictures, Office and iWork documents, audio, video, web pages, 3D models and more.
struct FilePreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != url {
            view.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.close()
    }
}
#endif
