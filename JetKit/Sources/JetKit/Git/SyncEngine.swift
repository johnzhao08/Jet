import Foundation

public struct SyncReport: Sendable {
    public var committed = false
    public var workingTreeChanged = false
    public var pushed = false
    public var hasRemote = true
    public var conflicts: [String] = []
    /// Notes saved as both versions because two devices edited them (distinct original paths).
    public var keptBoth: Set<String> = []

    /// A short plain-language message for the person, or nil when there is nothing to say.
    public var notice: String? {
        keptBoth.isEmpty ? nil : keptBoth.count == 1
            ? "1 note was edited on two devices. Both versions were kept."
            : "\(keptBoth.count) notes were edited on two devices. Both versions were kept."
    }

    public var summary: String {
        guard hasRemote else { return committed ? "Committed locally" : "No remote configured" }
        if !conflicts.isEmpty {
            return conflicts.count == 1 ? "Synced, 1 conflict resolved" : "Synced, \(conflicts.count) conflicts resolved"
        }
        return "Synced"
    }
}

/// The whole sync cycle: commit local work, fetch, merge, push.
public enum SyncEngine {
    /// Keeps an editor's disk check and replacement together with respect to Git checkout, per vault
    /// (keyed by its root path), so a long sync in one vault never holds up saving in another.
    static func workingTreeLock(for vaultPath: String) -> NSLock {
        VaultIO.forVault(path: vaultPath).lock
    }

    public static func sync(
        vaultPath: String,
        credentials: GitCredentials?,
        author: GitAuthor,
        deviceName: String,
        approvedRemote: GitRemoteEndpoints? = nil,
        userInitiated: Bool = false
    ) throws -> SyncReport {
        var report = SyncReport()
        let io = VaultIO.forVault(path: vaultPath)
        let repo = try GitRepository.openOrCreate(at: vaultPath)

        let endpoint = try repo.remoteEndpoints()
        if let endpoint { try endpoint.requireApproval(endpoint == approvedRemote) }

        let stamp = timestamp()
        // An update cut short last time is finished first, and local edits are committed in the same hold of
        // the lock so no editor save can land between the two.
        // The lock file keeps another Jet window or process out of the same steps.
        report.committed = try io.lock.withLock {
            try locked(io, repo, userInitiated) {
                var pending: (kept: Set<String>, copies: [GitRepository.PlannedCopy]) = ([], [])
                if let key = repo.pendingKey() {
                    pending = try io.guarded(key, userInitiated: userInitiated) {
                        try repo.finishPendingUpdate(conflictSuffix: conflictSuffix(stamp))
                    }
                    report.workingTreeChanged = true
                }
                let committed = try repo.commitAll(message: "Jet: \(deviceName) \(stamp)", author: author)
                // A note counts only if its copy made it into the commit; otherwise the incoming version stays in history.
                let written = Set(pending.copies.map(\.original))
                report.keptBoth.formUnion(pending.kept.subtracting(written).union(try repo.committedCopies(pending.copies)))
                return committed
            }
        }

        guard let endpoint else {
            report.hasRemote = false
            return report
        }

        // Another device may push between our fetch and push, so retry a couple of times.
        var lastError: Error?
        for _ in 0..<3 {
            try repo.fetch(credentials: credentials, approvedRemote: endpoint)
            let outcome = try io.lock.withLock {
                try locked(io, repo, userInitiated) {
                    try io.guarded(try repo.integrationKey(), userInitiated: userInitiated) {
                        try repo.integrateRemote(
                            author: author,
                            message: "Jet: merge on \(deviceName) \(stamp)",
                            conflictSuffix: conflictSuffix(stamp),
                            resolver: resolve
                        )
                    }
                }
            }
            if outcome.changedWorkingTree { report.workingTreeChanged = true }
            if case .merged(let conflicts, let kept) = outcome {
                report.conflicts += conflicts
                report.keptBoth.formUnion(kept)
            }

            guard try repo.needsPush() else { return report }
            do {
                try repo.push(credentials: credentials, approvedRemote: endpoint)
                report.pushed = true
                return report
            } catch let error as GitError where error.isNonFastForward {
                lastError = error
            }
        }
        throw lastError ?? GitError(code: -1, message: "Sync failed after several attempts")
    }

    /// Runs `body` holding the cross-process lock. Failing to get the lock counts toward the same strikes as
    /// any other step, so a vault that can never be locked ends in a plain pause instead of retrying forever.
    private static func locked<T>(_ io: VaultIO, _ repo: GitRepository, _ userInitiated: Bool, _ body: () throws -> T) throws -> T {
        let lock = try io.guarded("lock", userInitiated: userInitiated, clearsOthers: false,
                                  strike: "Jet couldn't get exclusive access to this vault. Close other Jet windows, then tap Sync.") {
            try repo.acquireSyncLock()
        }
        defer { lock.release() }
        return try body()
    }

    /// Handwriting merges stroke-by-stroke; everything else keeps both versions.
    static func resolve(_ conflict: MergeConflict) -> ConflictResolution {
        // The sidebar's manual order: this device's arrangement wins rather than leaving a copy.
        if conflict.path == VaultSession.orderFile, let ours = conflict.ours {
            return .write(ours)
        }
        if conflict.path.lowercased().hasSuffix(".ink"),
           let ours = conflict.ours, let theirs = conflict.theirs,
           let merged = InkMerge.merge(base: conflict.base, ours: ours, theirs: theirs) {
            return .write(merged)
        }
        return .keepBoth
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date())
    }

    static func conflictSuffix(_ stamp: String? = nil) -> String {
        "conflict \((stamp ?? timestamp()).replacingOccurrences(of: ":", with: "."))"
    }
}

/// The lock shared by one vault (keyed by its root path) that keeps note saves and Git checkout apart.
final class VaultIO: @unchecked Sendable {
    let lock = NSLock()

    // What sync remembers between runs, only touched while holding `lock`.
    private var pause: (key: String, reason: String)?
    private var failures: [String: Int] = [:]

    /// Runs one step of a sync. A step that is paused stays paused for automatic syncs until the situation
    /// changes (the person's own "Sync" always re-checks); three transient failures in a row also pause it.
    func guarded<T>(
        _ key: String, userInitiated: Bool, clearsOthers: Bool = true,
        strike: String = "This device couldn't save some notes. Check free space, then tap Sync.",
        _ body: () throws -> T
    ) throws -> T {
        if !userInitiated, let pause, pause.key == key { throw SyncPaused(reason: pause.reason) }
        do {
            let result = try body()
            if clearsOthers || pause?.key == key { pause = nil }
            failures[key] = nil
            return result
        } catch let paused as SyncPaused {
            pause = (key, paused.reason)
            throw paused
        } catch where error is SyncRetry || error is SyncInterrupted {
            let count = failures[key, default: 0] + 1
            failures[key] = count
            guard count >= 3 else { throw error }
            let paused = SyncPaused(reason: strike)
            pause = (key, paused.reason)
            throw paused
        }
    }

    private static let registry = NSLock()
    nonisolated(unsafe) private static var all: [String: VaultIO] = [:]

    private static func key(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func forVault(path: String) -> VaultIO {
        let key = key(path)
        return registry.withLock {
            if let io = all[key] { return io }
            let io = VaultIO()
            all[key] = io
            return io
        }
    }
}
