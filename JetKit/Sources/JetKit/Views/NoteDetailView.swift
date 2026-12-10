import Darwin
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
    @State private var failedURL: URL?
    #if os(macOS)
    @State private var refreshDeferred = false
    #endif

    private struct FileIdentity: Equatable {
        let url: URL
        let inode: ino_t
        let device: dev_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(url: URL) {
            var info = stat()
            let result = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return stat(path, &info)
            }
            guard result == 0 else { return nil }
            self.url = url
            inode = info.st_ino
            device = info.st_dev
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct Snapshot {
        let identity: FileIdentity
        let pages: PDFPages
        let model: InkNoteModel
    }

    var body: some View {
        let url = session.url(for: path)
        Group {
            if let snapshot, snapshot.identity.url == url {
                InkNoteView(session: session, path: path, pdf: snapshot.pages, model: snapshot.model)
            } else if failedURL == url {
                // Locked or damaged: Quick Look can still show it (and ask for a password).
                FilePreview(url: url)
            } else {
                ProgressView()
            }
        }
        .onChange(of: url, initial: true) { refresh(url) }
        .onChange(of: session.contentVersion) { refresh(url) }
        #if os(macOS)
        .onChange(of: snapshot?.model.isUsingCanvasTool) { _, usingTool in
            if usingTool == false, refreshDeferred { refresh(url) }
        }
        #endif
    }

    private func refresh(_ url: URL) {
        let current = snapshot.flatMap { $0.identity.url == url ? $0 : nil }
        #if os(iOS)
        // PencilKit installs the PDF at creation. Keep sharing and rendering on that snapshot.
        if current != nil { return }
        #else
        refreshDeferred = false
        #endif
        let identity = FileIdentity(url: url)
        if let identity, current?.identity == identity { return }
        #if os(macOS)
        if current?.model.isUsingCanvasTool == true {
            refreshDeferred = true
            return
        }
        #endif
        guard let identity, let pages = PDFPages(url: url) else {
            // Keep an open editor through a temporary read failure and retry on the next change.
            failedURL = url
            return
        }
        let notes = VaultSession.annotationsPath(for: path)
        let model = current?.model ?? InkNoteModel(url: session.url(for: notes), location: session.location(for: notes))
        failedURL = nil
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
