import Foundation
import CryptoKit

/// What a note file looked like when an edit started from it: missing, or its SHA-256.
public enum FileBase: Codable, Equatable, Sendable {
    case absent
    case sha256(String)

    public static func of(_ data: Data?) -> FileBase {
        guard let data else { return .absent }
        return .sha256(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
}

/// An edit that could not be written to its note, kept outside the vault. One record belongs to one
/// editor instance for one failure episode; its `base` (the file it was written against) never changes.
public struct RecoveryRecord: Codable, Equatable, Sendable {
    public var format = 1
    public let id: UUID
    public let vaultID: UUID
    public var relativePath: String
    public let base: FileBase
    public var content: Data
    public var reason: String
    public let created: Date
    public var updated: Date

    public init(id: UUID, vaultID: UUID, relativePath: String, base: FileBase, content: Data, reason: String,
                created: Date = Date(), updated: Date = Date()) {
        self.id = id
        self.vaultID = vaultID
        self.relativePath = relativePath
        self.base = base
        self.content = content
        self.reason = reason
        self.created = created
        self.updated = updated
    }
}

/// Where a note lives: its vault, the vault's current folder and its path inside it. The vault ID (not
/// the folder) keys recovery records, so they survive the folder moving (iPadOS containers change path).
public struct NoteLocation: Equatable, Sendable {
    public let vaultID: UUID
    public let root: URL
    public let relativePath: String

    public init(vaultID: UUID, root: URL, relativePath: String) {
        self.vaultID = vaultID
        self.root = root
        self.relativePath = relativePath
    }

    /// A note opened outside any vault session: its own folder stands in for the vault.
    public static func standalone(_ url: URL) -> NoteLocation {
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let digest = Array(SHA256.hash(data: Data(folder.path.utf8)).prefix(16))
        let uuid = digest.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
        return NoteLocation(vaultID: uuid, root: folder, relativePath: url.lastPathComponent)
    }
}

public struct RecoveryStoreError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

/// Unsaved note content kept outside the vault after a failed save, so a crash, a quit or a closed
/// window cannot lose it. Nothing here is written back into a note automatically: the editor offers
/// each record (Restore or Discard) the next time the note opens.
///
/// Layout: `<base>/<vault ID>/<record ID>.jetrecovery`, one binary property list per record.
public enum NoteRecovery {
    /// Where recovery files live. Tests point this at a temporary folder.
    nonisolated(unsafe) public static var baseDirectory: URL = {
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("Jet/Recovery", isDirectory: true)
    }()

    static let fileExtension = "jetrecovery"

    private static func folder(_ vaultID: UUID) -> URL {
        baseDirectory.appendingPathComponent(vaultID.uuidString, isDirectory: true)
    }

    private static func file(_ id: UUID, vaultID: UUID) -> URL {
        folder(vaultID).appendingPathComponent("\(id.uuidString).\(fileExtension)")
    }

    // MARK: Store

    private static func fail(_ what: String, _ path: String) -> RecoveryStoreError {
        let reason = errno == 0 ? "" : ": \(String(cString: strerror(errno)))"
        return RecoveryStoreError(message: "Jet couldn’t \(what) its recovery folder (\(path))\(reason).")
    }

    /// Makes sure `path` is a real folder (not a link) owned by this user and closed to others.
    private static func ensureDirectory(_ path: String) throws {
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw fail("create", path) }
        func check() throws -> stat {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw fail("read", path) }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
                errno = 0
                throw fail("trust", path)
            }
            return info
        }
        var info = try check()
        if info.st_mode & 0o077 != 0 {
            guard chmod(path, 0o700) == 0 else { throw fail("secure", path) }
            info = try check()
            guard info.st_mode & 0o077 == 0 else { errno = 0; throw fail("secure", path) }
        }
    }

    /// Writes (or replaces) the record as one file, atomically. Throws when it could not be made durable.
    public static func store(_ record: RecoveryRecord) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)

        let base = baseDirectory
        try? FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ensureDirectory(base.path)
        let vaultFolder = folder(record.vaultID)
        try ensureDirectory(vaultFolder.path)

        let final = file(record.id, vaultID: record.vaultID)
        let temporary = vaultFolder.appendingPathComponent(".\(record.id.uuidString).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw fail("write", temporary.path) }
        var written = false
        defer {
            close(descriptor)
            if !written { unlink(temporary.path) }
        }
        guard fchmod(descriptor, 0o600) == 0 else { throw fail("secure", temporary.path) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw fail("write", temporary.path)
                }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw fail("write", temporary.path) }
        guard rename(temporary.path, final.path) == 0 else { throw fail("write", final.path) }
        written = true

        var info = stat()
        guard lstat(final.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              info.st_uid == getuid() else {
            unlink(final.path)
            errno = 0
            throw fail("verify", final.path)
        }
    }

    // MARK: Read

    /// Every readable record of a vault, newest first. Leftover half-written files are deleted;
    /// files that are of an unknown format or cannot be decoded are skipped and left on disk.
    public static func records(vaultID: UUID) -> [RecoveryRecord] {
        let folder = folder(vaultID)
        // A link or foreign folder is never read from or cleaned: nothing there is Jet's.
        guard isTrustedDirectory(baseDirectory.path), isTrustedDirectory(folder.path) else { return [] }
        guard let directory = openVaultDirectory(vaultID) else { return [] }
        defer { close(directory) }
        let names = entryNames(directory)
        var result: [RecoveryRecord] = []
        for name in names {
            if isTemporaryName(name) {
                unlinkat(directory, name, 0)
            } else if name.hasSuffix("." + fileExtension), !name.hasPrefix("."),
                      UUID(uuidString: String(name.dropLast(fileExtension.count + 1))) != nil {
                // Only regular files: a symlink named like a record is never followed.
                if let record = decode(directory: directory, name: name) { result.append(record) }
            }
        }
        return result.sorted { $0.updated > $1.updated }
    }

    /// Entry names of the already opened directory (not of its path, which could have been swapped since).
    private static func entryNames(_ directory: Int32) -> [String] {
        let copy = dup(directory)
        guard copy >= 0, let stream = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            return []
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    /// A real folder (not a link) owned by this user.
    private static func isTrustedDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
    }

    /// Exactly the names `store` makes: `.<record UUID>.<UUID>.tmp`.
    static func isTemporaryName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return false }
        let parts = name.dropFirst().dropLast(4).split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { UUID(uuidString: String($0)) != nil }
    }

    /// Whether the record is still there as a regular file, without reading it (cheap enough for rendering).
    /// Returns false for a directory or symlink in its place, so neither is offered as a record.
    public static func exists(id: UUID, vaultID: UUID) -> Bool {
        var info = stat()
        return lstat(file(id, vaultID: vaultID).path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// The vault's recovery folder opened without following links: the base folder and the vault folder
    /// are each opened with O_NOFOLLOW, so a symlinked component fails instead of redirecting. Callers
    /// work relative to the returned descriptor and must close it.
    private static func openVaultDirectory(_ vaultID: UUID) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let baseDescriptor = open(baseDirectory.path, flags)
        guard baseDescriptor >= 0 else { return nil }
        defer { close(baseDescriptor) }
        var info = stat()
        guard fstat(baseDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return nil }
        let descriptor = openat(baseDescriptor, vaultID.uuidString, flags)
        guard descriptor >= 0 else { return nil }
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    public static func load(id: UUID, vaultID: UUID) -> RecoveryRecord? {
        guard let directory = openVaultDirectory(vaultID) else { return nil }
        defer { close(directory) }
        return decode(directory: directory, name: "\(id.uuidString).\(fileExtension)")
    }

    private static func decode(directory: Int32, name: String) -> RecoveryRecord? {
        // Never follow a symlink or open a non-regular file named like a record.
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { close(descriptor); return nil }
        let data = try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).readToEnd()
        guard let data,
              let record = try? PropertyListDecoder().decode(RecoveryRecord.self, from: data),
              record.format == 1 else { return nil }
        return record
    }

    // MARK: Remove

    public static func remove(id: UUID, vaultID: UUID) {
        // unlinkat, not removeItem: if something replaced the record with a directory, it must not be deleted
        // recursively, and a symlinked vault folder is never entered.
        guard let directory = openVaultDirectory(vaultID) else { return }
        defer { close(directory) }
        _ = unlinkat(directory, "\(id.uuidString).\(fileExtension)", 0)
    }

    /// Deletes every record of a vault (the vault was forgotten).
    public static func removeVault(_ vaultID: UUID) {
        try? FileManager.default.removeItem(at: folder(vaultID))
    }
}

/// The recovered edit a note offers when it opens: which record, and when it was kept.
public struct RecoveryOffer: Equatable, Sendable {
    public let id: UUID
    public let date: Date
}
