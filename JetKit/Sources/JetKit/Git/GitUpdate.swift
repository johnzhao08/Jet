import Foundation
import libgit2

// Writing an update (fast-forward or merge result) into the vault without ever undoing it: check everything up
// front, write with libgit2's safe checkout, and keep a record so an interrupted update is finished, not undone.

/// Something unusual that Jet will not retry on its own. Plain wording, no Git terms.
struct SyncPaused: LocalizedError {
    let reason: String
    var errorDescription: String? { "Sync is paused to protect your notes. \(reason)" }
}

/// A refusal that may clear up by itself. Nothing was written.
struct SyncRetry: LocalizedError {
    let reason: String
    var errorDescription: String? { "Sync will try again shortly. \(reason)" }
}

/// Files were written but the update did not finish. Jet kept a record and finishes it on the next sync.
public struct SyncInterrupted: LocalizedError {
    public static let notice = "Sync couldn't finish combining changes. Your notes are safe and sync will finish next time."
    public var errorDescription: String? { Self.notice }
}

func hexString(_ oid: git_oid) -> String {
    var oid = oid
    var buffer = [CChar](repeating: 0, count: 41)
    git_oid_tostr(&buffer, 41, &oid)
    return String(cString: buffer)
}

func cBytes(_ pointer: UnsafePointer<CChar>) -> [UInt8] {
    Array(UnsafeBufferPointer(start: UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self), count: strlen(pointer)))
}

/// Key for comparing names the way a case-insensitive or normalizing filesystem would. Raw bytes, because
/// Swift's `String ==` treats NFC and NFD spellings as equal.
func foldKey(_ bytes: [UInt8]) -> [UInt8] {
    Array(String(decoding: bytes, as: UTF8.self).precomposedStringWithCanonicalMapping.lowercased().utf8)
}

private let hfsIgnorable: Set<UInt32> = Set(0x200C...0x200F).union(0x202A...0x202E).union(0x206A...0x206F).union([0xFEFF])

private func isDotGit(_ component: String) -> Bool {
    String(String.UnicodeScalarView(component.unicodeScalars.filter { !hfsIgnorable.contains($0.value) })).lowercased() == ".git"
}

private struct TreeSide {
    var id: git_oid
    var mode: UInt32
}

private struct Change {
    var name: String
    var old: TreeSide?
    var new: TreeSide?
    var sides: [TreeSide] { [old, new].compactMap { $0 } }
}


/// What the walks below collect: spellings of the names that matter, and every settings file.
private final class WalkBox {
    var relevant: Set<[UInt8]> = []
    var map: [[UInt8]: Set<[UInt8]>] = [:]
    var attributeFiles: [git_oid] = []
    var names: Set<[UInt8]> = []
}

private let nameCallback: git_treewalk_cb = { root, entry, payload in
    guard let entry, let payload, let name = git_tree_entry_name(entry) else { return 0 }
    let box = Unmanaged<WalkBox>.fromOpaque(payload).takeUnretainedValue()
    box.names.insert(foldKey((root.map(cBytes) ?? []) + cBytes(name)))
    return 0
}

private let spellingCallback: git_treewalk_cb = { root, entry, payload in
    guard let entry, let payload, let name = git_tree_entry_name(entry) else { return 0 }
    let box = Unmanaged<WalkBox>.fromOpaque(payload).takeUnretainedValue()
    let full = (root.map(cBytes) ?? []) + cBytes(name)
    let key = foldKey(full)
    if box.relevant.contains(key) { box.map[key, default: []].insert(full) }
    return 0
}

private let attributeCallback: git_treewalk_cb = { _, entry, payload in
    guard let entry, let payload, let name = git_tree_entry_name(entry) else { return 0 }
    let box = Unmanaged<WalkBox>.fromOpaque(payload).takeUnretainedValue()
    if git_tree_entry_type(entry) == GIT_OBJECT_BLOB, foldKey(cBytes(name)) == Array(".gitattributes".utf8) {
        box.attributeFiles.append(git_tree_entry_id(entry).pointee)
    }
    return 0
}

#if DEBUG
extension GitRepository {
    /// Selftest hooks: runs just before the branch moves; counts how often an update was checked.
    nonisolated(unsafe) static var beforeRefMove: (() throws -> Void)?
    nonisolated(unsafe) static var preflightRuns = 0
    /// Runs after the pending record is saved and just before files are written.
    nonisolated(unsafe) static var beforeCheckout: (() throws -> Void)?
    /// Makes the ignore-rules lookup fail, as an unreadable rules file or a libgit2 error would.
    nonisolated(unsafe) static var failIgnoreLookup = false
    /// Makes reading HEAD's tree fail when staging, as a damaged object store would.
    nonisolated(unsafe) static var failHeadTreeRead = false
    /// Makes reading a copy's entry in HEAD's tree fail with an error other than "not found".
    nonisolated(unsafe) static var failCopyTreeRead = false
    /// Replaces the lock call (returns what flock would, with errno set) and shortens its wait.
    nonisolated(unsafe) static var lockCall: ((Int32) -> Int32)?
    nonisolated(unsafe) static var lockWait: TimeInterval?
    /// Makes publishing the record fail the way a folder without exclusive rename or hard links does.
    nonisolated(unsafe) static var publishFailure: (rename: Int32, link: Int32)?
    /// Called before each durable save of the `.git` folder; returning true makes that save fail.
    nonisolated(unsafe) static var failDirectorySync: (() -> Bool)?
}
#endif

/// What one changed file on disk is, compared with the versions in the update.
private enum Disposition {
    case missing
    /// Already holds the incoming bytes: nothing to write.
    case target
    /// Still the old version: the normal case.
    case old
    /// A prefix of the incoming bytes that an earlier, cut-short run could have written (blob of those bytes).
    case half(git_oid, UInt32)
    /// Something else: newer work that must never be overwritten.
    case newerLocal
}

private struct Inspection {
    var disposition: Disposition
    /// Hash and mode of what was read, for noticing that the file changed afterwards. Never the bytes.
    var fingerprint: String
}

extension GitRepository {
    // MARK: Pending record

    private static let recordUnreadable = SyncPaused(reason: "Jet's record of an unfinished update can't be read.")
    static let maxRecordBytes = 262_144

    struct PendingUpdate {
        var branch: String
        var old: git_oid?
        var target: git_oid
        /// Original paths of notes saved as two copies by this update, so a retry can still report them.
        var keptBoth: [String] = []
        /// Where this update put the copy of a note with newer local work (original path -> exact copy path),
        /// so a retry reuses that one file and nothing else.
        var places: [Place] = []
        /// Earlier copy paths this update stopped using. Jet's stale index entry for each is removed
        /// (the file stays on disk) before the update finishes, so an excluded or edited file is never committed.
        var stale: [Place] = []
        var key: String { "p:\(old.map(hexString) ?? "none")>\(hexString(target))" }
    }

    struct Place: Equatable {
        var original: String
        var destination: String
    }

    /// A path as the record may hold it: relative, made of real names, on one line.
    static func isRecordablePath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.first != 0x2F, !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains {
            $0.isEmpty || $0 == "." || $0 == ".." || isDotGit(String($0))
        }
    }

    private var gitDirectory: String { String(cString: git_repository_path(repo)) }
    private var pendingPath: String { (gitDirectory as NSString).appendingPathComponent("jet-pending-update") }

    private func syncGitDirectory() throws {
        #if DEBUG
        if GitRepository.failDirectorySync?() == true { throw SyncRetry(reason: "Jet couldn't save its progress.") }
        #endif
        let fd = Darwin.open(gitDirectory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw SyncRetry(reason: "Jet couldn't save its progress.") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw SyncRetry(reason: "Jet couldn't save its progress.") }
    }

    private static func parse(_ hex: Substring) -> git_oid? {
        var oid = git_oid()
        guard hex.utf8.count == 40, hex.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }),
              git_oid_fromstr(&oid, String(hex)) == 0 else { return nil }
        return oid
    }

    static func serialize(_ record: PendingUpdate) -> [UInt8] {
        var text = "jet-pending-update 1\nbranch \(record.branch)\nold \(record.old.map(hexString) ?? "none")\ntarget \(hexString(record.target))\n"
        for path in record.keptBoth { text += "copy \(path)\n" }
        for place in record.places { text += "place \(place.original)\nto \(place.destination)\n" }
        for place in record.stale { text += "stale \(place.original)\nto \(place.destination)\n" }
        return Array(text.utf8)
    }

    /// True when `a` and `b` hold the same things, compared byte for byte (Swift's `==` folds NFC and NFD).
    static func sameRecord(_ a: PendingUpdate, _ b: PendingUpdate) -> Bool {
        func bytes(_ list: [String]) -> [[UInt8]] { list.map { Array($0.utf8) } }
        return Array(a.branch.utf8) == Array(b.branch.utf8) && a.old.map(hexString) == b.old.map(hexString)
            && hexString(a.target) == hexString(b.target) && bytes(a.keptBoth) == bytes(b.keptBoth)
            && bytes(a.places.map(\.original)) == bytes(b.places.map(\.original))
            && bytes(a.places.map(\.destination)) == bytes(b.places.map(\.destination)) && bytes(a.stale.map(\.original)) == bytes(b.stale.map(\.original))
            && bytes(a.stale.map(\.destination)) == bytes(b.stale.map(\.destination))
    }

    /// The one reader of a record's bytes. Malformed text, NUL bytes and anything unexpected are refused;
    /// nothing is decoded leniently.
    static func parseRecord(_ bytes: [UInt8]) throws -> PendingUpdate {
        guard bytes.count <= maxRecordBytes, !bytes.contains(0), String(bytes: bytes, encoding: .utf8) != nil else {
            throw recordUnreadable
        }
        let lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        var valid: Int32 = 0
        guard lines.count >= 5, lines.last?.isEmpty == true, lines[0] == "jet-pending-update 1",
              lines[1].hasPrefix("branch "), lines[2].hasPrefix("old "), lines[3].hasPrefix("target "),
              let target = parse(lines[3].dropFirst(7)) else { throw recordUnreadable }
        let branch = String(lines[1].dropFirst(7))
        let prefix = Array("refs/heads/".utf8)
        guard Array(branch.utf8).count > prefix.count, Array(branch.utf8).starts(with: prefix),
              git_reference_name_is_valid(&valid, branch) == 0, valid == 1 else { throw recordUnreadable }
        let oldText = lines[2].dropFirst(4)
        let old = oldText == "none" ? nil : parse(oldText)
        guard oldText == "none" || old != nil else { throw recordUnreadable }
        var kept: [String] = [], places: [Place] = [], stale: [Place] = []
        var names = Set<[UInt8]>(), originals = Set<[UInt8]>() // copy and copy-place paths, each once
        func take(_ path: Substring) throws -> String {
            let text = String(path)
            guard isRecordablePath(text), names.insert(Array(text.utf8)).inserted else { throw recordUnreadable }
            return text
        }
        var position = 4
        let end = lines.count - 1
        while position < end {
            let line = lines[position]
            if line.hasPrefix("copy ") {
                kept.append(try take(line.dropFirst(5)))
                position += 1
            } else if line.hasPrefix("place ") || line.hasPrefix("stale "), position + 1 < end, lines[position + 1].hasPrefix("to ") {
                let isStale = line.hasPrefix("stale ")
                let original = String(line.dropFirst(6))
                let destination = try take(lines[position + 1].dropFirst(3))
                // The original is one of the note paths of the update (it may also be listed as kept).
                guard isRecordablePath(original), original.utf8.elementsEqual(destination.utf8) == false,
                      isStale || originals.insert(Array(original.utf8)).inserted else { throw recordUnreadable }
                if isStale { stale.append(Place(original: original, destination: destination)) } else { places.append(Place(original: original, destination: destination)) }
                position += 2
            } else {
                throw recordUnreadable
            }
        }
        return PendingUpdate(branch: branch, old: old, target: target, keptBoth: kept, places: places, stale: stale)
    }

    /// nil when there is no record. A record that is not exactly what Jet writes is never trusted.
    func readPending() throws -> PendingUpdate? {
        var info = stat()
        if lstat(pendingPath, &info) != 0 {
            if errno == ENOENT { return nil }
            throw Self.recordUnreadable
        }
        let fd = Darwin.open(pendingPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.recordUnreadable }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG, opened.st_size <= Self.maxRecordBytes else {
            throw Self.recordUnreadable
        }
        guard let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd(), !data.isEmpty else {
            throw Self.recordUnreadable
        }
        return try Self.parseRecord(Array(data))
    }

    /// Key of the record for remembering a pause; nil when there is none.
    func pendingKey() -> String? {
        do { return try readPending()?.key } catch { return "p:unreadable" }
    }

    /// Saves the record durably, and only when none exists. Throws before any file is written if that fails.
    func writePending(_ record: PendingUpdate) throws { try savePending(record, replacing: false) }

    /// Saves a changed record over the existing one in one step (a retry that chose where copies go).
    func replacePending(_ record: PendingUpdate) throws { try savePending(record, replacing: true) }

    private func savePending(_ original: PendingUpdate, replacing: Bool) throws {
        var record = original
        var seen = Set<[UInt8]>()
        record.keptBoth = record.keptBoth.filter { seen.insert(Array($0.utf8)).inserted }
        let bytes = Self.serialize(record)
        // What is saved must read back as exactly what was meant, byte for byte.
        guard bytes.count <= Self.maxRecordBytes, let back = try? Self.parseRecord(bytes), Self.sameRecord(back, record) else {
            throw SyncPaused(reason: "This update involves note names that Jet can't keep track of safely.")
        }
        let failed = SyncRetry(reason: "Jet couldn't save its progress.")
        let temporary = pendingPath + ".\(getpid()).\(UUID().uuidString).tmp"
        let fd = Darwin.open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failed }
        var written = 0
        while written < bytes.count {
            let count = bytes[written...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if count <= 0 { break }
            written += count
        }
        let saved = written == bytes.count && fsync(fd) == 0
        close(fd)
        guard saved else { unlink(temporary); throw failed }
        if replacing {
            guard rename(temporary, pendingPath) == 0 else { unlink(temporary); throw failed }
            try syncGitDirectory()
            return
        }
        // Publish without replacing: a record that appeared in the meantime is never overwritten.
        var code: Int32 = -1, reason: Int32 = 0
        #if DEBUG
        if let failure = GitRepository.publishFailure { reason = failure.rename } else {
            code = renamex_np(temporary, pendingPath, UInt32(RENAME_EXCL))
            reason = code == 0 ? 0 : errno
        }
        #else
        code = renamex_np(temporary, pendingPath, UInt32(RENAME_EXCL))
        reason = code == 0 ? 0 : errno
        #endif
        var linked = false
        if code != 0, reason == ENOTSUP || reason == EINVAL {
            linked = true
            #if DEBUG
            if let failure = GitRepository.publishFailure { code = -1; reason = failure.link } else {
                code = link(temporary, pendingPath)
                reason = code == 0 ? 0 : errno
            }
            #else
            code = link(temporary, pendingPath)
            reason = code == 0 ? 0 : errno
            #endif
            if code == 0 { unlink(temporary) }
        }
        guard code == 0 else {
            unlink(temporary)
            if reason == EEXIST { throw SyncRetry(reason: "An earlier update is still being finished.") }
            // A folder with neither exclusive rename nor hard links can't hold the record safely: not worth retrying.
            if linked { throw SyncPaused(reason: "This folder can't keep Jet's progress safely, so Jet can't sync here.") }
            throw failed
        }
        do { try syncGitDirectory() } catch {
            // Durable, checked cleanup: if the record can't be removed, that failure is the one reported.
            try clearPending()
            throw error
        }
    }

    func clearPending() throws {
        if unlink(pendingPath) != 0, errno != ENOENT { throw SyncRetry(reason: "Jet couldn't finish saving its progress.") }
        try syncGitDirectory()
    }

    // MARK: Cross-process lock

    /// Holds an exclusive lock on a file in `.git` until released, so two Jet windows or processes never run the
    /// same update at once (the in-process lock alone cannot see another process).
    final class SyncLock {
        private var fd: Int32
        fileprivate init(fd: Int32) { self.fd = fd }
        func release() {
            guard fd >= 0 else { return }
            flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
        deinit { release() }
    }

    static let lockPaused = SyncPaused(reason: "This folder doesn't allow Jet to lock it, so Jet can't sync here safely.")

    /// Real contention (another window) is waited out for `wait` seconds and then reported as a brief refusal;
    /// an interrupted call is simply made again; any other error will not go away by waiting and pauses.
    func acquireSyncLock(wait: TimeInterval = 2) throws -> SyncLock {
        var seconds = wait
        #if DEBUG
        seconds = GitRepository.lockWait ?? wait
        #endif
        let fd = Darwin.open(gitDirectory + "jet-sync.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SyncPaused(reason: "Jet can't open its sync lock file.") }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw SyncPaused(reason: "Jet can't open its sync lock file.")
        }
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            var code = flock(fd, LOCK_EX | LOCK_NB)
            #if DEBUG
            if let call = GitRepository.lockCall { code = call(fd) }
            #endif
            if code == 0 { return SyncLock(fd: fd) }
            let reason = errno
            if reason == EINTR { continue }
            guard reason == EWOULDBLOCK || reason == EAGAIN else {
                close(fd)
                throw Self.lockPaused
            }
            guard Date() < deadline else {
                close(fd)
                throw SyncRetry(reason: "Another Jet window is syncing.")
            }
            usleep(50_000)
        }
    }

    /// Under the vault lock, before committing and before any network: completes an update that was cut short.
    /// Returns the notes kept as copies and the copies written, so the caller can count only those that were committed.
    func finishPendingUpdate(conflictSuffix: String) throws -> (kept: Set<String>, copies: [PlannedCopy]) {
        guard let record = try readPending() else { return ([], []) }
        guard sameName(try currentBranchRef(), record.branch) else {
            throw SyncPaused(reason: "This vault's branch was changed by another app.")
        }
        let tip = try branchTip(record.branch)
        var copies: [PlannedCopy] = []
        let atTarget = tip.map { oidsEqual($0, record.target) } ?? false
        // Something else may already have moved the branch to the target. The files may not all be there yet, so
        // they are finished first; the record is cleared only afterwards.
        if !atTarget {
            guard tip.map({ tip in record.old.map { oidsEqual(tip, $0) } ?? false }) ?? (record.old == nil) else {
                throw SyncPaused(reason: "This vault's history was changed by another app.")
            }
        }
        let kept = try applyUpdate(
            branch: record.branch, old: record.old, target: record.target, isRetry: true,
            conflictSuffix: conflictSuffix, keptBoth: record.keptBoth, places: record.places, stale: record.stale,
            branchAtTarget: atTarget, onCopies: { copies = $0 })
        return (Set(record.keptBoth).union(kept), copies)
    }

    /// The originals of copies whose exact file (path and content id) is in HEAD's tree. A copy that an ignore
    /// rule excluded between the update and the commit is not there; the incoming version is still in history.
    func committedCopies(_ copies: [PlannedCopy]) throws -> Set<String> {
        guard !copies.isEmpty, let tip = try branchTip(try currentBranchRef()) else { return [] }
        var treeId = try treeOid(ofCommit: tip)
        var tree: OpaquePointer?
        try gitCheck(git_tree_lookup(&tree, repo, &treeId))
        defer { git_tree_free(tree) }
        var found = Set<String>()
        for copy in copies {
            var entry: OpaquePointer?
            var code = git_tree_entry_bypath(&entry, tree, copy.destination)
            defer { git_tree_entry_free(entry) }
            #if DEBUG
            if GitRepository.failCopyTreeRead { code = -1 }
            #endif
            if code == GIT_ENOTFOUND.rawValue { continue }
            try gitCheck(code)
            let mode = git_tree_entry_filemode(entry)
            if mode == GIT_FILEMODE_BLOB || mode == GIT_FILEMODE_BLOB_EXECUTABLE, oidsEqual(git_tree_entry_id(entry).pointee, copy.id) { found.insert(copy.original) }
        }
        return found
    }

    // MARK: Applying an update

    /// Writes the difference between `old` (the branch tip, nil when unborn) and `target` into the working tree,
    /// then moves the branch. Returns the notes that were kept as copies.
    ///
    /// Accepted limitation (same as the git command line): an app that saves a note after libgit2 has planned
    /// its actions and before it writes or removes that file can still lose that save. Right before the real
    /// checkout every changed file is read again, and the update stops with nothing written if one changed
    /// since it was settled, which leaves only the few milliseconds of the checkout itself.
    func applyUpdate(
        branch: String, old: git_oid?, target: git_oid, isRetry: Bool, conflictSuffix: String,
        keptBoth: [String] = [], places recorded: [Place] = [], stale recordedStale: [Place] = [], branchAtTarget: Bool = false,
        onCopies: (([PlannedCopy]) -> Void)? = nil
    ) throws -> Set<String> {
        var places = recorded, stale = recordedStale
        #if DEBUG
        GitRepository.preflightRuns += 1
        #endif
        var oldTree: OpaquePointer?, targetTree: OpaquePointer?, baseline: OpaquePointer?
        defer { git_tree_free(oldTree); git_tree_free(targetTree); git_tree_free(baseline) }
        var copies: [(name: String, id: git_oid)] = []
        var changes: [Change] = []
        var published = false
        var plan: [PlannedCopy] = []
        func planCopies() throws -> [PlannedCopy] {
            // A recorded place with no copy left (its note was restored) still goes stale, so it is unstaged.
            guard !copies.isEmpty || !places.isEmpty else { return [] }
            return try self.planCopies(copies, places: &places, stale: &stale, targetTree: targetTree!, conflictSuffix: conflictSuffix) {
                try replacePending(PendingUpdate(branch: branch, old: old, target: target, keptBoth: keptBoth, places: $0, stale: $1))
            }
        }
        do {
            oldTree = try treeOf(commit: old)
            targetTree = try treeOf(commit: target)
            changes = try changedPaths(from: oldTree!, to: targetTree!)
            var inspections: [Inspection] = []
            let context = InspectContext(isRetry: isRetry, rulesChanged: changes.contains { lastComponentFolds(to: ".gitignore", $0.name) },
                                         tracksMode: tracksFileMode)
            if !changes.isEmpty {
                var rootInfo = stat()
                guard stat(path, &rootInfo) == 0 else { throw SyncRetry(reason: "Jet couldn't open the vault folder.") }
                try preflight(changes, oldTree: oldTree!, targetTree: targetTree!, old: old, target: target, rootInfo: rootInfo)
                inspections = try changes.map { try inspect($0, rootInfo: rootInfo, context) }
                baseline = try settle(changes, inspections, oldTree: oldTree!, isRetry: isRetry, copies: &copies)
                try checkout(targetTree!, baseline: baseline!, dryRun: true)
            }
            if !isRetry {
                try writePending(PendingUpdate(branch: branch, old: old, target: target, keptBoth: keptBoth))
                published = true
            }
            #if DEBUG
            try GitRepository.beforeCheckout?()
            #endif
            if !changes.isEmpty {
                var rootInfo = stat()
                guard stat(path, &rootInfo) == 0 else { throw SyncRetry(reason: "Jet couldn't open the vault folder.") }
                let again = try changes.map { try inspect($0, rootInfo: rootInfo, context) }
                guard again.map(\.fingerprint) == inspections.map(\.fingerprint) else { throw Self.busy }
            }
            plan = try planCopies()
        } catch {
            // Nothing was written, so the record this attempt published must not outlive it. A record that
            // can't be removed is reported instead: the next sync then retries it safely.
            if published { try clearPending() }
            if error is SyncPaused || error is SyncRetry { throw error }
            throw SyncRetry(reason: error.localizedDescription)
        }

        do {
            if !changes.isEmpty { try checkout(targetTree!, baseline: baseline!, dryRun: false) }
            // The checkout may have installed ignore rules that exclude a chosen name: choose again (and keep
            // the record up to date) before anything is written there.
            plan = try planCopies()
            for copy in plan { try placeCopy(copy) }
            try reconcileIndex(changes, copies: plan, stale: stale, targetTree: targetTree!)
            let kept = Set(plan.map(\.original))
            onCopies?(plan)
            #if DEBUG
            try GitRepository.beforeRefMove?()
            #endif
            // Even when the branch is already at the target, it is checked and compared-and-swapped with itself:
            // a branch switch or a ref that moved during the work must keep the record, not clear it.
            try moveBranch(branch, from: branchAtTarget ? target : old, to: target)
            try clearPending()
            return kept
        } catch {
            throw SyncInterrupted()
        }
    }

    private static let busy = SyncRetry(reason: "A note is changing on this device, so the update will wait.")

    private func lastComponentFolds(to name: String, _ path: String) -> Bool {
        foldKey(Array((path.split(separator: "/", omittingEmptySubsequences: false).last ?? "").utf8)) == Array(name.utf8)
    }

    private var tracksFileMode: Bool {
        var config: OpaquePointer?
        guard git_repository_config_snapshot(&config, repo) == 0 else { return true }
        defer { git_config_free(config) }
        var value: Int32 = 1
        return git_config_get_bool(&value, config, "core.filemode") != 0 || value != 0
    }

    struct PlannedCopy {
        var original: String
        var destination: String
        var id: git_oid
    }

    private enum CopyState { case free, matches, taken }

    /// What is at a copy's reserved path. One open (no following of links, never blocking on odd files) and one
    /// fstat decide: only a plain file with exactly the incoming bytes counts as the copy, and never an ignored one.
    private func copyState(_ destination: String, _ data: Data) -> CopyState {
        var flag: Int32 = 0
        guard let ignored = try? isIgnored(destination, &flag), !ignored else { return .taken }
        let fd = Darwin.open(path + "/" + destination, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 { return errno == ENOENT ? .free : .taken }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == data.count else { return .taken }
        // End of file at once is an empty file, not an error; a real read error is still "taken".
        guard let read = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data() else { return .taken }
        return read == data ? .matches : .taken
    }

    /// Decides where each incoming version of a note with newer local work goes, and records it before anything
    /// is written. A place already in the record is reused only while it is still an exact sibling of its note
    /// (a damaged record can't point elsewhere), clashes with nothing, and its file is absent or exactly the copy.
    /// A place that is given up is kept in `stale` so Jet's staged entry for it is removed later.
    private func planCopies(
        _ copies: [(name: String, id: git_oid)], places: inout [Place], stale: inout [Place], targetTree: OpaquePointer,
        conflictSuffix: String, save: ([Place], [Place]) throws -> Void
    ) throws -> [PlannedCopy] {
        let box = WalkBox()
        _ = try withExtendedLifetime(box) {
            try gitCheck(git_tree_walk(targetTree, GIT_TREEWALK_PRE, nameCallback, Unmanaged.passUnretained(box).toOpaque()))
        }
        var reserved = box.names
        for path in places.map(\.destination) + stale.map(\.destination) { Self.reserve(Array(path.utf8), in: &reserved) }
        func parent(_ path: String) -> ArraySlice<UInt8> {
            let bytes = Array(path.utf8)
            return bytes[..<(bytes.lastIndex(of: 0x2F) ?? 0)]
        }
        func usable(_ place: Place) -> Bool {
            let key = foldKey(Array(place.destination.utf8))
            return parent(place.destination) == parent(place.original) && !box.names.contains(key)
                && !places.contains { $0.original != place.original && foldKey(Array($0.destination.utf8)) == key }
                && !stale.contains { foldKey(Array($0.destination.utf8)) == key }
        }
        let before = (places, stale)
        var plan: [PlannedCopy] = []
        for copy in copies {
            let data = try blobBytes(copy.id)
            if let place = places.first(where: { sameName($0.original, copy.name) }) {
                let valid = usable(place)
                if valid, copyState(place.destination, data) != .taken {
                    plan.append(PlannedCopy(original: copy.name, destination: place.destination, id: copy.id))
                    continue
                }
                places.removeAll { sameName($0.original, copy.name) }
                if valid { stale.append(place) }
            }
            let destination = try chooseCopyPath(for: copy.name, conflictSuffix: conflictSuffix, reserved: &reserved)
            places.append(Place(original: copy.name, destination: destination))
            plan.append(PlannedCopy(original: copy.name, destination: destination, id: copy.id))
        }
        // A place whose note no longer needs a copy is given up the same way.
        for place in places where !copies.contains(where: { sameName($0.name, place.original) }) {
            places.removeAll { $0 == place }
            if usable(place) { stale.append(place) }
        }
        if places != before.0 || stale != before.1 { try save(places, stale) }
        return plan
    }

    /// Writes the incoming version at its reserved path, never over anything. A file that is already there
    /// must be exactly that copy (from an earlier, cut-short run), so retries never pile up copies.
    private func placeCopy(_ copy: PlannedCopy) throws {
        let data = try blobBytes(copy.id)
        do {
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(copy.destination), options: .withoutOverwriting)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            guard copyState(copy.destination, data) == .matches else { throw error }
        }
    }

    /// Makes the index match the update for every changed path, so files that were settled without being
    /// written again (including ignored ones Jet wrote) are tracked and not committed as deletions.
    private func reconcileIndex(_ changes: [Change], copies: [PlannedCopy] = [], stale: [Place] = [], targetTree: OpaquePointer) throws {
        guard !changes.isEmpty || !copies.isEmpty || !stale.isEmpty else { return }
        var index: OpaquePointer?
        try gitCheck(git_repository_index(&index, repo))
        defer { git_index_free(index) }
        try gitCheck(git_index_read(index, 0))
        for change in changes {
            if let new = change.new {
                if let existing = git_index_get_bypath(index, change.name, 0),
                   oidsEqual(existing.pointee.id, new.id), existing.pointee.mode == new.mode { continue }
                var entry = git_index_entry()
                entry.mode = new.mode
                entry.id = new.id
                try change.name.withCString { cPath in
                    entry.path = cPath
                    try gitCheck(git_index_add(index, &entry))
                }
            } else if git_index_get_bypath(index, change.name, 0) != nil {
                try gitCheck(git_index_remove_bypath(index, change.name))
            }
        }
        // A copy path this update stopped using: Jet's own staged entry for it goes (the file stays on disk), unless
        // the entry isn't an incoming version or the target tracks that path.
        // The index and tree lookups fold case on some volumes, so the entry must match the path byte for byte, the
        // path must not fold to a target name or another place, and its id must be its own note's incoming version.
        let walk = WalkBox()
        _ = try withExtendedLifetime(walk) {
            try gitCheck(git_tree_walk(targetTree, GIT_TREEWALK_PRE, nameCallback, Unmanaged.passUnretained(walk).toOpaque()))
        }
        for place in stale {
            let key = foldKey(Array(place.destination.utf8))
            guard !walk.names.contains(key), !copies.contains(where: { foldKey(Array($0.destination.utf8)) == key }),
                  let entry = git_index_get_bypath(index, place.destination, 0), strcmp(entry.pointee.path, place.destination) == 0,
                  changes.contains(where: { sameName($0.name, place.original) && ($0.new.map { oidsEqual($0.id, entry.pointee.id) } ?? false) })
            else { continue }
            try gitCheck(git_index_remove(index, place.destination, 0))
        }
        // Copies are added to the index so the next commit has them. A name that is ignored now was already replaced.
        for copy in copies {
            var flag: Int32 = 0
            guard !(try isIgnored(copy.destination, &flag)) else { throw SyncRetry(reason: "A copy of a note is excluded from sync.") }
            var entry = git_index_entry()
            entry.mode = 0o100644
            entry.id = copy.id
            try copy.destination.withCString { cPath in
                entry.path = cPath
                try gitCheck(git_index_add(index, &entry))
            }
        }
        try gitCheck(git_index_write(index))
    }

    private func moveBranch(_ branch: String, from old: git_oid?, to target: git_oid) throws {
        guard sameName(try currentBranchRef(), branch) else { throw GitError(code: -1, message: "Branch changed") }
        var target = target
        var expected = old ?? git_oid() // all zero: the branch must not exist yet
        var ref: OpaquePointer?
        try gitCheck(git_reference_create_matching(&ref, repo, branch, &target, 1, &expected, "jet: update"))
        git_reference_free(ref)
    }

    private func treeOf(commit: git_oid?) throws -> OpaquePointer {
        var tree: OpaquePointer?
        if var commitId = commit {
            var object: OpaquePointer?
            try gitCheck(git_commit_lookup(&object, repo, &commitId))
            defer { git_commit_free(object) }
            try gitCheck(git_commit_tree(&tree, object))
        } else {
            var builder: OpaquePointer?
            try gitCheck(git_treebuilder_new(&builder, repo, nil))
            defer { git_treebuilder_free(builder) }
            var id = git_oid()
            try gitCheck(git_treebuilder_write(&id, builder))
            try gitCheck(git_tree_lookup(&tree, repo, &id))
        }
        return tree!
    }

    private func changedPaths(from oldTree: OpaquePointer, to newTree: OpaquePointer) throws -> [Change] {
        var options = git_diff_options()
        try gitCheck(git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION)))
        options.flags = GIT_DIFF_INCLUDE_TYPECHANGE.rawValue
        var diff: OpaquePointer?
        try gitCheck(git_diff_tree_to_tree(&diff, repo, oldTree, newTree, &options))
        defer { git_diff_free(diff) }
        var result: [Change] = []
        for index in 0..<git_diff_num_deltas(diff) {
            guard let delta = git_diff_get_delta(diff, index)?.pointee else { continue }
            let file = delta.status == GIT_DELTA_DELETED ? delta.old_file : delta.new_file
            guard let name = String(bytes: cBytes(file.path), encoding: .utf8) else {
                throw SyncPaused(reason: "An incoming note has a name Jet can't read.")
            }
            result.append(Change(
                name: name,
                old: delta.status == GIT_DELTA_ADDED ? nil : TreeSide(id: delta.old_file.id, mode: UInt32(delta.old_file.mode)),
                new: delta.status == GIT_DELTA_DELETED ? nil : TreeSide(id: delta.new_file.id, mode: UInt32(delta.new_file.mode))))
        }
        return result
    }

    func blobBytes(_ id: git_oid) throws -> Data {
        var id = id
        var blob: OpaquePointer?
        try gitCheck(git_blob_lookup(&blob, repo, &id))
        defer { git_blob_free(blob) }
        return Data(bytes: git_blob_rawcontent(blob), count: Int(git_blob_rawsize(blob)))
    }

    // MARK: Preflight

    /// Refuses, before anything is written, every update this writer cannot apply safely (the checks that do
    /// not depend on what is in the files on disk).
    private func preflight(
        _ changes: [Change], oldTree: OpaquePointer, targetTree: OpaquePointer, old: git_oid?, target: git_oid,
        rootInfo: stat
    ) throws {
        let pause = { SyncPaused(reason: $0) }
        for change in changes {
            for side in change.sides {
                if side.mode == 0o160000 { throw pause("An incoming change adds or removes a Git submodule.") }
                if side.mode == 0o120000 { throw pause("An incoming change includes a link, which Jet doesn't write.") }
                guard side.mode == 0o100644 || side.mode == 0o100755 else { throw pause("An incoming change has a kind of file Jet doesn't write.") }
            }
            let parts = change.name.split(separator: "/", omittingEmptySubsequences: false)
            if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || isDotGit(String($0)) }) {
                throw pause("An incoming note has a name that isn't allowed.")
            }
            if lastComponentFolds(to: ".gitattributes", change.name) {
                throw pause("An incoming change contains a Git settings file.")
            }
        }
        try checkNames(changes, oldTree: oldTree, targetTree: targetTree)
        try checkFilters(changes, commits: [old, target].compactMap { $0 })

        var folders = Set<String>()
        for change in changes {
            var prefix = ""
            for part in change.name.split(separator: "/").dropLast() {
                prefix += (prefix.isEmpty ? "" : "/") + part
                guard folders.insert(prefix).inserted else { continue }
                var info = stat()
                if lstat(path + "/" + prefix, &info) != 0 {
                    if errno == ENOENT { break }
                    throw pause("A folder in this vault can't be read.")
                }
                guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_dev == rootInfo.st_dev else {
                    throw pause("A folder in this vault is a shortcut or on another disk, so it isn't safe to update.")
                }
            }
        }
    }

    fileprivate struct InspectContext {
        var isRetry: Bool
        /// The update itself changes ignore rules, so Jet's own earlier run could have made a file ignored.
        var rulesChanged: Bool
        var tracksMode: Bool
    }

    /// Whether the ignore rules exclude `path`. A lookup that fails stops the update: an unknown answer is never "no".
    func isIgnored(_ path: String, _ flag: inout Int32) throws -> Bool {
        flag = 0
        var code = git_ignore_path_is_ignored(&flag, repo, path)
        #if DEBUG
        if GitRepository.failIgnoreLookup { code = -1 }
        #endif
        guard code == 0 else {
            throw SyncRetry(reason: "Jet couldn't check which notes are excluded from sync.")
        }
        return flag == 1
    }

    /// Reads one changed file (and only that one) and decides what it is. Keeps its hash, never its bytes.
    fileprivate func inspect(_ change: Change, rootInfo: stat, _ context: InspectContext) throws -> Inspection {
        let pause = { SyncPaused(reason: $0) }
        let fd = Darwin.open(path + "/" + change.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return Inspection(disposition: .missing, fingerprint: "missing") }
            throw pause("\(change.name) can't be read.")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_dev == rootInfo.st_dev else {
            throw pause("\(change.name) is linked to another file or isn't a plain file.")
        }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        var hash = git_oid()
        _ = try data.withUnsafeBytes { try gitCheck(git_odb_hash(&hash, $0.baseAddress, $0.count, GIT_OBJECT_BLOB)) }
        let diskMode: UInt32 = (info.st_mode & S_IXUSR) != 0 ? 0o100755 : 0o100644
        let fingerprint = hexString(hash) + (context.tracksMode ? " \(diskMode)" : "")
        func atMode(_ side: TreeSide) -> Bool { !context.tracksMode || side.mode == diskMode }

        var ignored: Int32 = 0
        if change.old == nil, try isIgnored(change.name, &ignored) {
            // An ignored file is the person's. It is accepted only as Jet's own earlier work: the incoming bytes,
            // or (when the update itself changes ignore rules) a non-empty start of them. Anything else pauses.
            let excluded = pause("\(change.name) is on this device but excluded from sync.")
            guard context.isRetry, let new = change.new else { throw excluded }
            if !oidsEqual(hash, new.id) {
                let theirs = try blobBytes(new.id)
                guard context.rulesChanged, !data.isEmpty, data.count < theirs.count, theirs.prefix(data.count) == data else { throw excluded }
            }
        }

        // A change of mode only, on a vault that ignores modes: old and incoming bytes are the same, so a clean
        // first attempt is the normal old version (the update changes nothing but the recorded mode).
        if !context.isRetry, !context.tracksMode, let old = change.old, let new = change.new,
           oidsEqual(old.id, new.id), oidsEqual(hash, old.id) {
            return Inspection(disposition: .old, fingerprint: fingerprint)
        }
        if let new = change.new, oidsEqual(hash, new.id), atMode(new) { return Inspection(disposition: .target, fingerprint: fingerprint) }
        if let old = change.old, oidsEqual(hash, old.id), atMode(old) { return Inspection(disposition: .old, fingerprint: fingerprint) }
        // Incoming bytes with a mode the person chose: settled, and their mode stays.
        if let new = change.new, oidsEqual(hash, new.id) { return Inspection(disposition: .target, fingerprint: fingerprint) }
        if context.isRetry, let new = change.new {
            let theirs = try blobBytes(new.id)
            if data.count < theirs.count, theirs.prefix(data.count) == data {
                var half = git_oid()
                _ = try data.withUnsafeBytes { try gitCheck(git_blob_create_from_buffer(&half, repo, $0.baseAddress, $0.count)) }
                return Inspection(disposition: .half(half, diskMode), fingerprint: fingerprint)
            }
        }
        return Inspection(disposition: .newerLocal, fingerprint: fingerprint)
    }

    /// Names that two filesystems would treat as one, or that change spelling in this update, pause.
    private func checkNames(_ changes: [Change], oldTree: OpaquePointer, targetTree: OpaquePointer) throws {
        var keys = Set<[UInt8]>()
        for change in changes {
            var prefix: [UInt8] = []
            for part in change.name.utf8.split(separator: 0x2F, omittingEmptySubsequences: false) {
                if !prefix.isEmpty { prefix.append(0x2F) }
                prefix += part
                keys.insert(foldKey(prefix))
            }
        }
        // Only spellings that touch a changed path or one of its folders are kept while walking.
        func spellings(_ tree: OpaquePointer) throws -> [[UInt8]: Set<[UInt8]>] {
            let box = WalkBox()
            box.relevant = keys
            _ = try withExtendedLifetime(box) {
                try gitCheck(git_tree_walk(tree, GIT_TREEWALK_PRE, spellingCallback, Unmanaged.passUnretained(box).toOpaque()))
            }
            return box.map
        }
        let before = try spellings(oldTree), after = try spellings(targetTree)
        for key in keys {
            let now = after[key] ?? [], was = before[key] ?? []
            if now.count > 1 || (!now.isEmpty && !was.isEmpty && now != was) {
                throw SyncPaused(reason: "Two notes differ only by capital letters or accents, which this device can't tell apart.")
            }
        }
    }

    private static let filterRefusal = SyncPaused(reason: "This vault uses Git filters or line-ending rules that Jet can't apply safely.")

    /// Anything that makes the files on disk differ from the stored bytes (filters, line endings, text encodings).
    private func checkFilters(_ changes: [Change], commits: [git_oid]) throws {
        let refusal = Self.filterRefusal
        try checkCommittedAttributes(commits)
        for commit in commits {
            var attrOptions = git_attr_options()
            attrOptions.version = UInt32(GIT_ATTR_OPTIONS_VERSION)
            attrOptions.flags = UInt32(GIT_ATTR_CHECK_INCLUDE_COMMIT)
            attrOptions.attr_commit_id = commit
            var filterOptions = git_filter_options()
            filterOptions.version = UInt32(GIT_FILTER_OPTIONS_VERSION)
            filterOptions.flags = GIT_FILTER_ATTRIBUTES_FROM_COMMIT.rawValue
            filterOptions.attr_commit_id = commit
            for change in changes {
                for attribute in ["filter", "working-tree-encoding", "ident"] {
                    var value: UnsafePointer<CChar>?
                    try gitCheck(git_attr_get_ext(&value, repo, &attrOptions, change.name, attribute))
                    if git_attr_value(value) != GIT_ATTR_VALUE_UNSPECIFIED, git_attr_value(value) != GIT_ATTR_VALUE_FALSE { throw refusal }
                }
                // Each side is tested with its own blob: some filters (line endings, `$Id$`) depend on the bytes.
                for side in change.sides {
                    var id = side.id
                    var blob: OpaquePointer?
                    try gitCheck(git_blob_lookup(&blob, repo, &id))
                    defer { git_blob_free(blob) }
                    var list: OpaquePointer?
                    try gitCheck(git_filter_list_load_ext(&list, repo, blob, change.name, GIT_FILTER_TO_WORKTREE, &filterOptions))
                    defer { git_filter_list_free(list) }
                    guard list != nil else { continue }
                    var output = git_buf()
                    defer { git_buf_dispose(&output) }
                    let code = git_filter_list_apply_to_blob(&output, list, blob)
                    guard code == 0, output.size == Int(git_blob_rawsize(blob)),
                          output.size == 0 || memcmp(output.ptr, git_blob_rawcontent(blob), output.size) == 0 else { throw refusal }
                }
            }
        }
    }

    /// Reads the committed settings files of both versions directly, so a local file or the index cannot hide
    /// them: nothing that sets a filter, a text encoding, `ident` or a macro is accepted.
    private func checkCommittedAttributes(_ commits: [git_oid]) throws {
        // Sizes are read from the object header before any content is loaded: an oversized settings file is
        // refused, never read into memory.
        let perFile: Int64 = 1_048_576, total: Int64 = 8 * 1_048_576
        var scanned: Int64 = 0
        for commit in commits {
            let tree = try treeOf(commit: commit)
            defer { git_tree_free(tree) }
            let box = WalkBox()
            _ = try withExtendedLifetime(box) {
                try gitCheck(git_tree_walk(tree, GIT_TREEWALK_PRE, attributeCallback, Unmanaged.passUnretained(box).toOpaque()))
            }
            for id in box.attributeFiles {
                var blobId = id
                var odb: OpaquePointer?
                try gitCheck(git_repository_odb(&odb, repo))
                defer { git_odb_free(odb) }
                var length = 0, kind = GIT_OBJECT_ANY
                try gitCheck(git_odb_read_header(&length, &kind, odb, &blobId))
                let size = Int64(length)
                scanned += size
                guard size <= perFile, scanned <= total else { throw Self.filterRefusal }
                for line in String(decoding: try blobBytes(id), as: UTF8.self).split(whereSeparator: \.isNewline) {
                    let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                    guard let first = words.first, !first.hasPrefix("#") else { continue }
                    if first.hasPrefix("[attr]") { throw Self.filterRefusal }
                    for word in words.dropFirst() {
                        let name = word.split(separator: "=", maxSplits: 1).first.map { $0.lowercased() } ?? ""
                        if ["filter", "working-tree-encoding", "ident"].contains(name) { throw Self.filterRefusal }
                    }
                }
            }
        }
    }

    // MARK: Settled baseline

    /// Returns the tree checkout should treat as "what was last written". Files the failed run half wrote
    /// count as old; newer local work is left alone and the incoming version becomes a copy.
    private func settle(
        _ changes: [Change], _ inspections: [Inspection], oldTree: OpaquePointer, isRetry: Bool,
        copies: inout [(name: String, id: git_oid)]
    ) throws -> OpaquePointer {
        var updates: [(name: String, id: git_oid?, mode: UInt32)] = []
        for (change, inspection) in zip(changes, inspections) {
            func drop() { if change.old != nil { updates.append((change.name, nil, 0)) } }
            func adopt(_ side: TreeSide) { updates.append((change.name, side.id, side.mode)) }
            switch inspection.disposition {
            case .missing:
                if !isRetry, change.old != nil { throw Self.busy }
                if isRetry { drop() }
            case .old:
                continue
            case .target:
                guard isRetry, let new = change.new else { throw Self.busy }
                adopt(new)
            case .half(let id, let mode):
                guard isRetry else { throw Self.busy }
                updates.append((change.name, id, mode))
            case .newerLocal:
                guard isRetry else { throw Self.busy }
                if let new = change.new {
                    adopt(new)
                    copies.append((change.name, new.id))
                } else {
                    drop()
                }
            }
        }
        guard !updates.isEmpty else {
            var same: OpaquePointer?
            try gitCheck(git_tree_lookup(&same, repo, git_tree_id(oldTree)))
            return same!
        }
        let names = updates.map { strdup($0.name)! }
        defer { names.forEach { free($0) } }
        var list: [git_tree_update] = []
        for (index, update) in updates.enumerated() {
            var item = git_tree_update()
            item.action = update.id == nil ? GIT_TREE_UPDATE_REMOVE : GIT_TREE_UPDATE_UPSERT
            if let id = update.id { item.id = id }
            item.filemode = git_filemode_t(rawValue: update.mode)
            item.path = UnsafePointer(names[index])
            list.append(item)
        }
        var id = git_oid()
        try gitCheck(git_tree_create_updated(&id, repo, oldTree, list.count, list))
        var tree: OpaquePointer?
        try gitCheck(git_tree_lookup(&tree, repo, &id))
        return tree!
    }

    private func checkout(_ tree: OpaquePointer, baseline: OpaquePointer, dryRun: Bool) throws {
        var options = git_checkout_options()
        try gitCheck(git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION)))
        var strategy = GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED.rawValue
            | GIT_CHECKOUT_DONT_REMOVE_EXISTING.rawValue
        if dryRun { strategy |= GIT_CHECKOUT_DRY_RUN.rawValue | GIT_CHECKOUT_DONT_WRITE_INDEX.rawValue }
        options.checkout_strategy = strategy
        options.baseline = baseline
        options.disable_filters = 1
        options.file_open_flags = O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW
        try gitCheck(git_checkout_tree(repo, tree, &options), "Could not update files")
    }
}
