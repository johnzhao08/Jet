import SwiftUI

/// Picks the right editor for the selected file.
struct NoteDetailView: View {
    let session: VaultSession
    let path: String

    @State private var history = false
    @State private var properties = false

    private var ext: String { (path as NSString).pathExtension.lowercased() }
    private var title: String {
        let name = (path as NSString).lastPathComponent
        return [.ink, .markdown].contains(FileKind(path: path)) ? (name as NSString).deletingPathExtension : name
    }

    private var fileSize: Int {
        (try? FileManager.default.attributesOfItem(atPath: session.url(for: path).path)[.size] as? Int) ?? 0
    }

    var body: some View {
        Group {
            switch FileKind(path: path) {
            case .ink:
                InkNoteView(session: session, path: path)
            case .markdown:
                MarkdownNoteView(session: session, path: path)
            case .text where fileSize < 4_000_000:
                PlainTextView(session: session, path: path)
            case .pdf:
                PDFFileView(session: session, path: path)
            case .image:
                ImageFileView(session: session, path: path)
            case .text, .other:
                FilePreview(url: session.url(for: path))
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            ShareLink(item: session.url(for: path)) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
            }
        }
        .toolbar {
            if VaultSession.noteExtensions.contains(ext) {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Version history", systemImage: "clock.arrow.circlepath") { history = true }
                        if FileKind(path: path) == .markdown {
                            Button("Edit properties", systemImage: "list.bullet.rectangle") { properties = true }
                        }
                    } label: { Label("Note actions", systemImage: "doc.badge.ellipsis") }
                }
            }
        }
        .sheet(isPresented: $history) {
            NavigationStack {
                NoteHistoryList(session: session, path: path)
                    .navigationTitle("Version history")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { history = false } } }
            }.sheetSize(width: 600, height: 460)
        }
        .sheet(isPresented: $properties) { PropertyEditorView(session: session, path: path) }
        .navigationTitle(title)
        .inlineTitle()
    }
}

private struct PDFFileView: View {
    let session: VaultSession
    let path: String
    @State private var snapshot: Snapshot?
    @State private var refreshDeferred = false

    private struct FileIdentity: Hashable {
        let url: URL
        let inode: UInt64?
        let device: UInt64?
        let modified: Date?
        let size: UInt64?

        init(url: URL) {
            self.url = url
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
            device = (attributes?[.systemNumber] as? NSNumber)?.uint64Value
            modified = attributes?[.modificationDate] as? Date
            size = (attributes?[.size] as? NSNumber)?.uint64Value
        }
    }

    private struct Snapshot {
        let identity: FileIdentity
        let pages: PDFPages?
        let model: InkNoteModel?
    }

    var body: some View {
        let url = session.url(for: path)
        Group {
            if let snapshot, snapshot.identity.url == url {
                if let pages = snapshot.pages, let model = snapshot.model {
                    InkNoteView(session: session, path: path, pdf: pages, model: model)
                } else {
                    // Locked or damaged: Quick Look can still show it (and ask for a password).
                    FilePreview(url: url)
                }
            } else {
                ProgressView()
            }
        }
        .onChange(of: url, initial: true) { refresh(url) }
        .onChange(of: session.contentVersion) { refresh(url) }
        #if os(macOS)
        .onChange(of: snapshot?.model?.isUsingCanvasTool) { _, usingTool in
            if usingTool == false, refreshDeferred { refresh(url) }
        }
        #endif
    }

    private func refresh(_ url: URL) {
        #if os(iOS)
        // PencilKit installs the PDF at creation. Keep sharing and rendering on that snapshot.
        if snapshot?.identity.url == url, snapshot?.pages != nil { return }
        #endif
        let identity = FileIdentity(url: url)
        refreshDeferred = false
        guard snapshot?.identity != identity else { return }
        if snapshot?.identity.url == url, snapshot?.model?.isUsingCanvasTool == true {
            refreshDeferred = true
            return
        }
        let pages = PDFPages(url: url)
        var model = snapshot?.identity.url == url ? snapshot?.model : nil
        if pages != nil, model == nil {
            let notes = VaultSession.annotationsPath(for: path)
            model = InkNoteModel(url: session.url(for: notes), location: session.location(for: notes))
        }
        snapshot = Snapshot(identity: identity, pages: pages, model: model)
    }
}

/// An image file, opened as a page to put pictures (and, on iPad, ink) on, like a PDF; the image file
/// itself never changes. Formats ImageIO can't read, like SVG, fall back to Quick Look.
private struct ImageFileView: View {
    let session: VaultSession
    let path: String
    @State private var page: PDFPages?
    @State private var loaded = false

    var body: some View {
        Group {
            if let page {
                InkNoteView(session: session, path: path, pdf: page)
            } else if loaded {
                FilePreview(url: session.url(for: path))
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            ShareLink(item: session.url(for: path)) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
            } else {
                ProgressView()
            }
        }
        .task(id: path) {
            loaded = false
            let url = session.url(for: path)
            // Wrapping a big photo takes a moment: do it off the main thread, once per file.
            page = await Task.detached(priority: .userInitiated) { PDFPages(imageAt: url) }.value
            loaded = true
        }
    }
}

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
extension Image {
    init(platformImage: NSImage) { self.init(nsImage: platformImage) }
}
#else
import UIKit
typealias PlatformImage = UIImage
extension Image {
    init(platformImage: UIImage) { self.init(uiImage: platformImage) }
}
#endif
