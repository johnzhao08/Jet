import CoreGraphics
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// A vault the app knows about. `location` is a folder name inside the app's Documents on iPad
/// (the container path changes between launches) and an absolute path on the Mac.
public struct VaultRef: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var name: String
    public var location: String

    public init(id: UUID = UUID(), name: String, location: String) {
        self.id = id
        self.name = name
        self.location = location
    }

    public var url: URL {
        #if os(macOS)
        URL(fileURLWithPath: location)
        #else
        AppModel.vaultsDirectory.appendingPathComponent(location)
        #endif
    }
}

@MainActor
@Observable
public final class AppModel {
    public var vaults: [VaultRef] = []
    public var session: VaultSession?
    /// Files handed to Jet by another app before a vault was open; imported once one is.
    public var pendingImports: [URL] = []

    #if DEBUG
    /// Result of a UI test's cleanup launch ("ok" or "failed: ..."), shown for the test runner to read.
    public var uiTestCleanupStatus: String?
    #endif

    private static let vaultsKey = "jet.vaults"
    private static let lastVaultKey = "jet.lastVault"

    public init() {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["JET_UI_TEST_VAULT"], let id = UUID(uuidString: value) {
            let name = "JetUITest-\(id.uuidString)"
            #if os(macOS)
            // The UI test passes a folder it created and removes itself. The app removes only the two
            // UUID-scoped children there (vault and recovery); the test runner owns the parent.
            let parent = ProcessInfo.processInfo.environment["JET_UI_TEST_DIR"].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.temporaryDirectory
            let root = parent.appendingPathComponent(name)
            let ref = VaultRef(id: id, name: name, location: root.path)
            #else
            let ref = VaultRef(id: id, name: name, location: name)
            let root = ref.url
            #endif
            // The UI test's final relaunch: delete exactly this run's vault and recovery folders, open nothing.
            if ProcessInfo.processInfo.environment["JET_UI_TEST_CLEANUP"] == "1" {
                var failures: [String] = []
                for url in [root, root.deletingLastPathComponent().appendingPathComponent("\(name)-Recovery")] {
                    do { try FileManager.default.removeItem(at: url) } catch let error as NSError {
                        let missing = error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError
                            || error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
                        if !missing { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
                    }
                }
                uiTestCleanupStatus = failures.isEmpty ? "ok" : "failed: " + failures.joined(separator: "; ")
                return
            }
            do {
                if !FileManager.default.fileExists(atPath: root.path) {
                    try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
                    try "# Root\n".write(to: root.appendingPathComponent("Root.md"), atomically: true, encoding: .utf8)
                    try "# Another\n".write(to: root.appendingPathComponent("Another.md"), atomically: true, encoding: .utf8)
                    try "# Nested\n".write(to: root.appendingPathComponent("Folder/Nested.md"), atomically: true, encoding: .utf8)
                }
                // A multi-page PDF for the zoom UI test.
                if let count = ProcessInfo.processInfo.environment["JET_UI_TEST_PDF_PAGES"].flatMap(Int.init), count > 0,
                   !FileManager.default.fileExists(atPath: root.appendingPathComponent("Pages.pdf").path) {
                    var page = CGRect(x: 0, y: 0, width: 612, height: 792)
                    if let pdf = CGContext(root.appendingPathComponent("Pages.pdf") as CFURL, mediaBox: &page, nil) {
                        for _ in 0..<count { pdf.beginPDFPage(nil); pdf.endPDFPage() }
                        pdf.closePDF()
                    }
                }
                // A failed save left unsaved text for Root.md: it is offered for Restore when the note opens.
                // Recovery storage moves to a throwaway folder; only this Debug-only vault does that.
                if let text = ProcessInfo.processInfo.environment["JET_UI_TEST_RECOVERY"] {
                    NoteRecovery.baseDirectory = root.deletingLastPathComponent().appendingPathComponent("\(name)-Recovery")
                    try? FileManager.default.removeItem(at: NoteRecovery.baseDirectory)
                    let base = try Data(contentsOf: root.appendingPathComponent("Root.md"))
                    try NoteRecovery.store(RecoveryRecord(
                        id: id, vaultID: id, relativePath: "Root.md", base: FileBase.of(base),
                        content: Data(text.utf8), reason: "UI test"))
                }
                vaults = [ref]
                session = VaultSession(ref: ref)
            } catch { fatalError("Could not create UI test vault: \(error)") }
            return
        }
        #endif
        if let data = UserDefaults.standard.data(forKey: Self.vaultsKey),
           let saved = try? JSONDecoder().decode([VaultRef].self, from: data) {
            vaults = saved
        }
        if let last = UserDefaults.standard.string(forKey: Self.lastVaultKey),
           let ref = vaults.first(where: { $0.id.uuidString == last }),
           FileManager.default.fileExists(atPath: ref.url.path) {
            session = VaultSession(ref: ref)
        }
    }

    /// Files opened in Jet from elsewhere: Finder (Open With, a double-click, the Dock icon), another
    /// app's share sheet or "Open in", or dropped on the window. A file that's already in one of your
    /// vaults opens right there (switching vault if needed); anything else is copied into the open
    /// vault, into `folder` if given.
    public func receive(_ urls: [URL], into folder: String? = nil) {
        var outside: [URL] = []
        var opened = false
        for url in urls where url.isFileURL {
            if let folder, let session, let (ref, path) = locate(url), ref.id == session.ref.id {
                // Already in this vault and dropped on a folder: that's a move.
                session.move(path, into: folder)
                opened = true
            } else if !opened, let (ref, path) = locate(url) {
                opened = true
                // A refused switch (unprotected edits) leaves the current vault alone: this path is not in it.
                guard open(ref) else { continue }
                session?.refreshTree()
                session?.selection = path
            } else if locate(url) == nil {
                outside.append(url)
            }
        }
        guard !outside.isEmpty else { return }
        if let session {
            session.requestImport(outside, into: folder)
        } else {
            pendingImports += outside
        }
    }

    public func receive(_ url: URL) { receive([url]) }

    /// The vault holding `url` and its path inside it, if it's in one of the vaults Jet knows.
    public func locate(_ url: URL) -> (VaultRef, String)? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        for ref in vaults {
            let root = ref.url.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(root + "/") else { continue }
            let relative = String(path.dropFirst(root.count + 1))
            // Hidden things (.git, a PDF's annotations) aren't opened as notes.
            guard !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
            return (ref, relative)
        }
        return nil
    }

    public func importPending() {
        guard let session, !pendingImports.isEmpty else { return }
        let urls = pendingImports
        pendingImports = []
        session.requestImport(urls)
    }

    /// iPadOS sometimes hands over a copy in Documents/Inbox; once imported it's just clutter.
    private static func removeInboxCopy(_ url: URL) {
        let inbox = vaultsDirectory.appendingPathComponent("Inbox").standardizedFileURL.path
        if url.standardizedFileURL.path.hasPrefix(inbox + "/") { try? FileManager.default.removeItem(at: url) }
    }

    /// Where new vaults are created.
    public nonisolated static var vaultsDirectory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        return documents.appendingPathComponent("Jet")
        #else
        return documents
        #endif
    }

    public static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }

    public var authorName: String {
        get { UserDefaults.standard.string(forKey: "jet.authorName") ?? Self.deviceName }
        set { UserDefaults.standard.set(newValue, forKey: "jet.authorName") }
    }

    public var authorEmail: String {
        get { UserDefaults.standard.string(forKey: "jet.authorEmail") ?? "jet@localhost" }
        set { UserDefaults.standard.set(newValue, forKey: "jet.authorEmail") }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(vaults) {
            UserDefaults.standard.set(data, forKey: Self.vaultsKey)
        }
    }

    private func freshFolder(named name: String) throws -> URL {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, !clean.hasPrefix(".") else { throw JetError("Give the vault a name.") }
        let url = Self.vaultsDirectory.appendingPathComponent(clean)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw JetError("A folder named “\(clean)” already exists.")
        }
        try FileManager.default.createDirectory(at: Self.vaultsDirectory, withIntermediateDirectories: true)
        return url
    }

    private func register(name: String, url: URL) -> VaultRef {
        #if os(macOS)
        let ref = VaultRef(name: name, location: url.path)
        #else
        let ref = VaultRef(name: name, location: url.lastPathComponent)
        #endif
        vaults.append(ref)
        persist()
        return ref
    }

    public func createVault(name: String) throws {
        let url = try freshFolder(named: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try ".DS_Store\n".write(to: url.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try Self.welcomeNote.write(to: url.appendingPathComponent("Welcome.md"), atomically: true, encoding: .utf8)
        _ = try GitRepository.create(at: url.path)
        open(register(name: url.lastPathComponent, url: url))
    }

    public func cloneVault(remote: String, name: String, username: String, token: String, allowHTTP: Bool = false) async throws {
        let endpoint = try GitRemoteURL(remote.trimmingCharacters(in: .whitespacesAndNewlines))
        let url = try freshFolder(named: name)
        let credentials = token.isEmpty ? nil : GitCredentials(username: username.isEmpty ? "git" : username, password: token)
        let path = url.path
        try await Task.detached(priority: .userInitiated) {
            _ = try GitRepository.clone(from: endpoint.value, to: path, credentials: credentials, allowHTTP: allowHTTP)
        }.value
        let ref = register(name: url.lastPathComponent, url: url)
        Keychain.set(token, for: ref.id.uuidString)
        UserDefaults.standard.set(username, forKey: "vault.\(ref.id.uuidString).username")
        UserDefaults.standard.set([endpoint.value, endpoint.value], forKey: "vault.\(ref.id.uuidString).approvedRemotes")
        open(ref)
    }

    /// Mac only: use any folder (an existing Obsidian vault, a git checkout) as a vault.
    public func addExistingFolder(_ url: URL) {
        if let existing = vaults.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
            open(existing)
        } else {
            open(register(name: url.lastPathComponent, url: url))
        }
    }

    /// Opens the vault. Returns false when it did not open (its folder is missing, or the open vault
    /// holds edits that exist only in memory); callers must not act as if the vault were open then.
    /// Opening the vault that is already open keeps its session, with its editors and unprotected edits.
    @discardableResult
    public func open(_ ref: VaultRef) -> Bool {
        guard FileManager.default.fileExists(atPath: ref.url.path) else { return false }
        if session?.ref.id == ref.id { return true }
        // Switching vaults drops the open session, so it must not drop edits that exist only in memory.
        if session != nil, !closeVault() { return false }
        session = VaultSession(ref: ref)
        UserDefaults.standard.set(ref.id.uuidString, forKey: Self.lastVaultKey)
        return true
    }

    /// Closes the open vault. Refuses (and says why on the vault) while an edit is only in memory.
    @discardableResult
    public func closeVault() -> Bool {
        if let session {
            let unprotected = session.protectEdits()
            guard unprotected.isEmpty else {
                session.fileOperationError = "Jet couldn’t save or back up your changes to \(unprotected.joined(separator: ", ")), so the vault stayed open. Fix the problem shown at the top of the note, or use Save a Copy…, then try again."
                return false
            }
        }
        session = nil
        UserDefaults.standard.removeObject(forKey: Self.lastVaultKey)
        return true
    }

    /// Removes the vault from the list. Files are only deleted when asked.
    public func forget(_ ref: VaultRef, deleteFiles: Bool) {
        if session?.ref.id == ref.id, !closeVault() { return }
        vaults.removeAll { $0.id == ref.id }
        persist()
        Keychain.set("", for: ref.id.uuidString)
        NoteRecovery.removeVault(ref.id)
        if deleteFiles { try? FileManager.default.removeItem(at: ref.url) }
    }

    private static let welcomeNote = """
    # Welcome to Jet

    Jet keeps your notes as plain files in a folder, and syncs that folder with **git**.

    - Text notes are Markdown (`.md`). Link notes with `[[Note name]]`.
    - Handwritten notes (`.ink`) open straight into drawing on iPad.
    - Embed a handwritten note in a text note with `![[Sketch.ink]]`.

    ## Sync

    - [ ] Open **Sync settings** (bottom of the sidebar)
    - [ ] Paste the HTTPS URL of a git repository and an access token
    - [ ] Clone the same repository on your other device

    """
}

public struct JetError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
