import Foundation
import PencilKit
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Pictures copied elsewhere (a screenshot, Photos, a web page, Finder) and pasted onto a handwritten page or PDF.
enum PicturePaste {
    /// The type to read a copied picture as. Copies usually offer several: the ones the vault keeps as they
    /// are come first, so a screenshot stays a sharp PNG instead of becoming a JPEG by way of TIFF.
    static func pictureType(in types: [String]) -> String? {
        let pictures = types.filter { identifier in
            guard let type = UTType(identifier), !type.isDynamic else { return false }
            return type.conforms(to: .image)
        }
        for preferred in [UTType.png, .jpeg, .gif, .heic, .tiff] where pictures.contains(preferred.identifier) {
            return preferred.identifier
        }
        return pictures.first
    }

    /// Whether handwriting was copied (with the lasso). That can carry a picture of itself too, but
    /// PencilKit pastes it as strokes.
    static func carriesInk(_ types: [String]) -> Bool {
        types.contains { $0 == PKAppleDrawingTypeIdentifier as String || $0.hasPrefix("com.apple.pencilkit") }
    }

    /// A copied picture ready to be saved in the vault.
    struct Ready: Sendable {
        let data: Data
        let type: UTType?
        /// Its suggested file name, without extension.
        let name: String?
    }

    /// A copied picture that hasn't been readied yet. Reading a file waits until then.
    struct Copied: Sendable {
        let type: UTType?
        let name: String?
        let reading: @Sendable () -> Data?
    }

    /// Readies copied pictures away from the main thread, leaving out any that can't be read: a big photo
    /// takes a quarter of a second or more to scale down, which would hold up writing.
    /// `VaultSession.addImage` then keeps the bytes as they are.
    static func prepare(_ copied: [Copied]) async -> [Ready] {
        await Task.detached(priority: .userInitiated) {
            // All read first: a copied file may only be there for a moment.
            copied.map { ($0, $0.reading()) }.compactMap { picture, data in
                guard let data, let ready = ImageFiles.prepareForVault(data, type: picture.type) else { return nil }
                return Ready(data: ready.data, type: UTType(filenameExtension: ready.ext), name: picture.name)
            }
        }.value
    }
}

#if os(macOS)
extension PicturePaste {
    /// Whether Paste would find a picture. Copied files count by what they are, not by the icon
    /// Finder puts beside them.
    @MainActor
    static func carriesPicture(_ pasteboard: NSPasteboard) -> Bool {
        let files = fileURLs(on: pasteboard)
        if !files.isEmpty { return files.contains(where: isPicture) }
        return pictureType(in: pasteboard.types?.map(\.rawValue) ?? []) != nil
    }

    @MainActor
    static func copied(on pasteboard: NSPasteboard) -> [Copied] {
        let files = fileURLs(on: pasteboard)
        if !files.isEmpty {
            return files.filter(isPicture).map { url in
                Copied(type: UTType(filenameExtension: url.pathExtension), name: url.deletingPathExtension().lastPathComponent) {
                    try? Data(contentsOf: url)
                }
            }
        }
        return (pasteboard.pasteboardItems ?? []).compactMap { item in
            guard let type = pictureType(in: item.types.map(\.rawValue)),
                  let data = item.data(forType: NSPasteboard.PasteboardType(type)) else { return nil }
            return Copied(type: UTType(type), name: nil) { data }
        }
    }

    @MainActor
    private static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private static func isPicture(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }
}
#else
extension PicturePaste {
    /// Whether Paste would find a picture, from the copied types alone (reading the contents asks the user).
    @MainActor
    static func carriesPicture(_ pasteboard: UIPasteboard) -> Bool {
        let types = pasteboard.types(forItemSet: nil)?.flatMap { $0 } ?? []
        return !carriesInk(types) && pictureType(in: types) != nil
    }

    /// The copied picture, ready to save.
    @MainActor
    static func load(_ provider: NSItemProvider) async -> Ready? {
        guard let type = pictureType(in: provider.registeredTypeIdentifiers) else { return nil }
        let name = provider.suggestedName.map { suggested in
            // Only a real extension goes: "Fig. 2" keeps its number.
            let file = suggested as NSString
            return UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true ? file.deletingPathExtension : suggested
        }
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in continuation.resume(returning: data) }
        }
        guard let data else { return nil }
        return await prepare([Copied(type: UTType(type), name: name) { data }]).first
    }
}
#endif
