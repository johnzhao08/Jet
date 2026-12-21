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

    /// Saves the copied pictures in the vault: each one's path and pixel size.
    @MainActor
    static func save(from pasteboard: NSPasteboard, in session: VaultSession) -> [(path: String, pixels: CGSize)] {
        var paths: [String] = []
        let files = fileURLs(on: pasteboard)
        if !files.isEmpty {
            for url in files.filter(isPicture) {
                guard let data = try? Data(contentsOf: url),
                      let path = session.addImage(data, type: UTType(filenameExtension: url.pathExtension),
                                                  named: url.deletingPathExtension().lastPathComponent) else { continue }
                paths.append(path)
            }
        } else if let type = pictureType(in: pasteboard.types?.map(\.rawValue) ?? []),
                  let data = pasteboard.data(forType: NSPasteboard.PasteboardType(type)),
                  let path = session.addImage(data, type: UTType(type)) {
            paths.append(path)
        }
        return paths.map { ($0, ImageFiles.pixelSize(of: session.url(for: $0)) ?? CGSize(width: 800, height: 600)) }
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

    /// The copied picture's data, type and suggested name (without extension).
    @MainActor
    static func load(_ provider: NSItemProvider) async -> (data: Data, type: UTType?, name: String?)? {
        guard let type = pictureType(in: provider.registeredTypeIdentifiers) else { return nil }
        let name = provider.suggestedName.map { suggested in
            // Only a real extension goes: "Fig. 2" keeps its number.
            let file = suggested as NSString
            return UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true ? file.deletingPathExtension : suggested
        }
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in continuation.resume(returning: data) }
        }
        return data.map { ($0, UTType(type), name) }
    }
}
#endif
