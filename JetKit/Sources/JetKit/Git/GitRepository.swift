import Foundation
import CryptoKit
import libgit2
import JetGitSupport

public struct GitError: LocalizedError {
    public let code: Int32
    public let message: String

    public var isAuth: Bool { code == GIT_EAUTH.rawValue }
    public var isNonFastForward: Bool { code == GIT_ENONFASTFORWARD.rawValue }

    public var errorDescription: String? {
        isAuth ? "Authentication failed. Check the username and access token in Sync settings." : message
    }
}

public struct GitCredentials: Sendable {
    public var username: String
    public var password: String
    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public struct GitAuthor: Sendable {
    public var name: String
    public var email: String
    public init(name: String, email: String) {
        self.name = name
        self.email = email
    }
}

/// One file that both sides changed since the common ancestor.
public struct MergeConflict {
    public let path: String
    public let base: Data?
    public let ours: Data?
    public let theirs: Data?
}

public enum ConflictResolution {
    /// Replace the file with merged content.
    case write(Data)
    /// Keep the local version in place and save the remote one next to it as a conflict copy.
    case keepBoth
}

public enum MergeOutcome: Equatable {
    case nothingToMerge
    case upToDate
    case fastForward
    case merged(conflicts: [String])

    public var changedWorkingTree: Bool {
        switch self {
        case .fastForward, .merged: return true
        default: return false
        }
    }
}

@discardableResult
func gitCheck(_ code: Int32, _ context: String = "") throws -> Int32 {
    guard code < 0 else { return code }
    var detail = "git error \(code)"
    if let err = git_error_last(), let msg = err.pointee.message {
        detail = String(cString: msg)
    }
    throw GitError(code: code, message: context.isEmpty ? detail : "\(context): \(detail)")
}

private final class CallbackBox {
    let credentials: GitCredentials?
    let endpoint: GitRemoteURL
    var attempts = 0
    var pushError: String?

    init(_ credentials: GitCredentials?, endpoint: GitRemoteURL) {
        self.credentials = credentials
        self.endpoint = endpoint
    }

    var redirects: git_remote_redirect_t {
        // Plain HTTP has no certificate callback. libgit2's NONE still permits same-host redirects.
        endpoint.isHTTP ? GIT_REMOTE_REDIRECT_NONE : GIT_REMOTE_REDIRECT_INITIAL
    }

    var callbacks: git_remote_callbacks {
        var callbacks = git_remote_callbacks()
        git_remote_init_callbacks(&callbacks, UInt32(GIT_REMOTE_CALLBACKS_VERSION))
        callbacks.credentials = credentialsCallback
        callbacks.certificate_check = certificateCallback
        callbacks.payload = Unmanaged.passUnretained(self).toOpaque()
        return callbacks
    }
}

private func refuseRedirect() -> Int32 {
    git_error_set_str(Int32(GIT_ERROR_NET.rawValue), "Git remote redirected to a different host. Update the remote URL in Sync settings.")
    return GIT_EUSER.rawValue
}

private let credentialsCallback: git_credential_acquire_cb = { out, url, _, allowedTypes, payload in
    guard let payload else { return GIT_EAUTH.rawValue }
    let box = Unmanaged<CallbackBox>.fromOpaque(payload).takeUnretainedValue()
    guard let url, let requested = try? GitRemoteURL(String(cString: url)),
          requested.host == box.endpoint.host, !requested.isHTTP || box.endpoint.isHTTP else {
        return refuseRedirect()
    }
    box.attempts += 1
    // libgit2 re-asks after a rejected credential; stop instead of looping forever.
    guard box.attempts <= 2, let creds = box.credentials else { return GIT_EAUTH.rawValue }
    guard allowedTypes & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0 else { return GIT_EAUTH.rawValue }
    return git_credential_userpass_plaintext_new(out, creds.username, creds.password)
}

#if DEBUG
/// Test seam: SHA-256 fingerprints (lowercase hex of the DER certificate) of self-signed certificates that
/// the HTTPS redirect self-test may trust. This whole block is compiled only into DEBUG builds, which is how
/// the dev tools (`swift build` for Dev/jet-selftest) and `swift test` build JetKit. Release builds, including
/// the shipped apps, contain no such code, so no vault, config file, environment variable or UserDefaults
/// value can make Jet accept an untrusted certificate. Only an exact fingerprint match is accepted, and the
/// host check in `certificateCallback` still runs first.
enum TestTrust {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fingerprints: Set<String> = []

    static var trustedCertificateSHA256: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return fingerprints }
        set { lock.lock(); defer { lock.unlock() }; fingerprints = newValue }
    }

    static func trusts(_ cert: UnsafePointer<git_cert>) -> Bool {
        guard cert.pointee.cert_type == GIT_CERT_X509 else { return false }
        let x509 = UnsafeRawPointer(cert).assumingMemoryBound(to: git_cert_x509.self).pointee
        guard let data = x509.data else { return false }
        let digest = SHA256.hash(data: Data(bytes: data, count: x509.len))
        return trustedCertificateSHA256.contains(digest.map { String(format: "%02x", $0) }.joined())
    }
}
#endif

private let certificateCallback: git_transport_certificate_check_cb = { cert, valid, host, payload in
    guard let payload, let host else { return GIT_ECERTIFICATE.rawValue }
    let box = Unmanaged<CallbackBox>.fromOpaque(payload).takeUnretainedValue()
    // The HTTP credential callback receives the original URL, even after libgit2 redirects.
    // Enforce the host on the new TLS connection before libgit2 can send any HTTP headers.
    guard String(cString: host).lowercased() == box.endpoint.host else { return refuseRedirect() }
    #if DEBUG
    if valid == 0, let cert, TestTrust.trusts(cert) { return 0 }
    #endif
    return GIT_PASSTHROUGH.rawValue
}

private let pushUpdateCallback: git_push_update_reference_cb = { _, status, payload in
    if let status, let payload {
        let box = Unmanaged<CallbackBox>.fromOpaque(payload).takeUnretainedValue()
        box.pushError = String(cString: status)
    }
    return 0
}

/// Thin wrapper over the parts of libgit2 that Jet's sync needs.
public final class GitRepository {
    let repo: OpaquePointer
    public let path: String

    private static let initialize = jet_git_init()

    private init(repo: OpaquePointer, path: String) {
        self.repo = repo
        self.path = path
    }

    deinit { git_repository_free(repo) }

    // MARK: Opening

    public static func isRepository(at path: String) -> Bool {
        FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git"))
    }

    public static func open(at path: String) throws -> GitRepository {
        try gitCheck(initialize, "Could not initialize Git")
        var repo: OpaquePointer?
        try gitCheck(git_repository_open(&repo, path), "Could not open repository")
        return try validated(GitRepository(repo: repo!, path: path))
    }

    /// Refuses repositories whose Git setup reaches outside the vault (core.worktree, gitfiles, linked
    /// worktrees), so sync never commits or checks out files elsewhere on disk.
    private static func validated(_ result: GitRepository) throws -> GitRepository {
        func resolved(_ path: String) -> String? {
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            var value = String(cString: real)
            if !value.hasSuffix("/") { value += "/" }
            return value
        }
        let refusal = JetError("This folder's Git setup points outside the vault, so Jet won't sync it.")
        let repo = result.repo
        var info = stat()
        let gitDir = (result.path as NSString).appendingPathComponent(".git")
        guard git_repository_is_bare(repo) == 0, git_repository_is_worktree(repo) == 0,
              lstat(gitDir, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              let root = resolved(result.path), let expectedGit = resolved(gitDir),
              let workdir = git_repository_workdir(repo).flatMap({ resolved(String(cString: $0)) }),
              let gitPath = git_repository_path(repo).flatMap({ resolved(String(cString: $0)) }),
              let common = git_repository_commondir(repo).flatMap({ resolved(String(cString: $0)) }),
              workdir == root, gitPath == expectedGit, common == expectedGit
        else { throw refusal }
        return result
    }

    public static func create(at path: String, branch: String = "main") throws -> GitRepository {
        try gitCheck(initialize, "Could not initialize Git")
        var repo: OpaquePointer?
        try gitCheck(git_repository_init(&repo, path, 0), "Could not create repository")
        let result = GitRepository(repo: repo!, path: path)
        try gitCheck(git_repository_set_head(repo, "refs/heads/\(branch)"))
        return result
    }

    public static func openOrCreate(at path: String) throws -> GitRepository {
        if isRepository(at: path) { return try open(at: path) }
        try refuseBareRepository(at: path)
        return try create(at: path)
    }

    /// A folder that is itself a Git directory (bare repository: HEAD, objects, refs at the root, no `.git`)
    /// must not get a nested `.git` that would stage the repository's internals. A vault inside another
    /// repository's worktree is unaffected: `git_repository_init` makes an independent nested repository.
    private static func refuseBareRepository(at path: String) throws {
        try gitCheck(initialize, "Could not initialize Git")
        var found: OpaquePointer?
        let opened = git_repository_open_ext(&found, path, UInt32(GIT_REPOSITORY_OPEN_NO_SEARCH.rawValue), nil)
        if opened == 0 { git_repository_free(found) }
        let fm = FileManager.default
        let looksBare = ["HEAD", "objects", "refs"].allSatisfy {
            fm.fileExists(atPath: (path as NSString).appendingPathComponent($0))
        }
        if opened == 0 || looksBare {
            throw JetError("This folder's Git setup points outside the vault, so Jet won't sync it.")
        }
    }

    public static func clone(
        from url: String, to path: String, credentials: GitCredentials?, allowHTTP: Bool = false
    ) throws -> GitRepository {
        let endpoint = try GitRemoteURL(url)
        try GitRemoteEndpoints(fetch: endpoint, push: endpoint).requireApproval(!endpoint.isHTTP || allowHTTP)
        try gitCheck(initialize, "Could not initialize Git")
        var options = git_clone_options()
        git_clone_options_init(&options, UInt32(GIT_CLONE_OPTIONS_VERSION))
        let box = CallbackBox(credentials, endpoint: endpoint)
        options.fetch_opts.callbacks = box.callbacks
        options.fetch_opts.follow_redirects = box.redirects
        options.fetch_opts.callbacks.remote_ready = { remote, _, payload in
            guard let payload, let remote else { return GIT_EUSER.rawValue }
            let box = Unmanaged<CallbackBox>.fromOpaque(payload).takeUnretainedValue()
            do {
                let endpoints = try GitRepository.prepare(remote)
                guard endpoints.fetch == box.endpoint, endpoints.push == box.endpoint else {
                    throw JetError("Git configuration rewrote the clone URL. Enter the destination URL directly.")
                }
                return 0
            } catch {
                git_error_set_str(Int32(GIT_ERROR_NET.rawValue), error.localizedDescription)
                return GIT_EUSER.rawValue
            }
        }

        var repo: OpaquePointer?
        try withExtendedLifetime(box) {
            _ = try gitCheck(git_clone(&repo, endpoint.value, path, &options), "Clone failed")
        }
        return try validated(GitRepository(repo: repo!, path: path))
    }

    // MARK: Remote

    private func configuredURL(_ name: String) throws -> String? {
        var config: OpaquePointer?
        try gitCheck(git_repository_config_snapshot(&config, repo))
        defer { git_config_free(config) }
        var value: UnsafePointer<CChar>?
        let code = git_config_get_string(&value, config, "remote.origin.\(name)")
        if code == GIT_ENOTFOUND.rawValue { return nil }
        try gitCheck(code)
        return value.map { String(cString: $0) }
    }

    public var remoteURL: String? { try? configuredURL("url") }

    private static func endpoints(of remote: OpaquePointer) throws -> GitRemoteEndpoints {
        guard let url = git_remote_url(remote) else { throw JetError("Origin is missing a fetch URL.") }
        return try GitRemoteEndpoints(fetch: GitRemoteURL(String(cString: url)),
                                      push: GitRemoteURL(String(cString: git_remote_pushurl(remote) ?? url)))
    }

    private static func prepare(_ remote: OpaquePointer) throws -> GitRemoteEndpoints {
        let endpoints = try endpoints(of: remote)
        try gitCheck(git_remote_set_instance_url(remote, endpoints.fetch.value))
        try gitCheck(git_remote_set_instance_pushurl(remote, endpoints.push.value))
        return endpoints
    }

    private func withOrigin<T>(_ action: (OpaquePointer) throws -> T) throws -> T? {
        // Validate the configured URLs as well as libgit2's effective URLs after lookup.
        guard let url = try configuredURL("url"), !url.isEmpty else {
            if let push = try configuredURL("pushurl"), !push.isEmpty {
                throw JetError("Origin is missing a fetch URL.")
            }
            return nil
        }
        _ = try GitRemoteURL(url)
        if let push = try configuredURL("pushurl"), !push.isEmpty { _ = try GitRemoteURL(push) }
        var remote: OpaquePointer?
        try gitCheck(git_remote_lookup(&remote, repo, "origin"), "Could not load origin")
        defer { git_remote_free(remote) }
        return try action(remote!)
    }

    func remoteEndpoints() throws -> GitRemoteEndpoints? {
        try withOrigin(Self.endpoints)
    }

    func proposedRemote(_ url: GitRemoteURL) throws -> GitRemoteEndpoints {
        func withRewrittenURL<T>(_ value: String, _ action: (OpaquePointer) throws -> T) throws -> T {
            var remote: OpaquePointer?
            try gitCheck(git_remote_create_anonymous(&remote, repo, value))
            defer { git_remote_free(remote) }
            return try action(remote!)
        }
        guard let push = try configuredURL("pushurl"), !push.isEmpty else {
            return try withRewrittenURL(url.value, Self.endpoints)
        }
        _ = try GitRemoteURL(push)
        // Explicit pushurl uses insteadOf, ignoring pushInsteadOf.
        return try withRewrittenURL(url.value) { remote in
            let fetch = try GitRemoteURL(String(cString: git_remote_url(remote)))
            let pushURL = try withRewrittenURL(push) { remote in
                try GitRemoteURL(String(cString: git_remote_url(remote)))
            }
            return GitRemoteEndpoints(fetch: fetch, push: pushURL)
        }
    }

    public func setRemoteURL(_ url: String, approvedRemote: GitRemoteEndpoints) throws {
        let url = try GitRemoteURL(url)
        let endpoints = try proposedRemote(url)
        try endpoints.requireApproval(endpoints == approvedRemote)
        var remote: OpaquePointer?
        if try configuredURL("url") == nil, try configuredURL("pushurl") == nil {
            try gitCheck(git_remote_create(&remote, repo, "origin", url.value), "Could not add remote")
            git_remote_free(remote)
        } else {
            try gitCheck(git_remote_set_url(repo, "origin", url.value), "Could not update remote")
        }
    }

    // MARK: Refs

    /// Full name of the checked-out branch, e.g. `refs/heads/main` (works before the first commit too).
    public func currentBranchRef() throws -> String {
        var ref: OpaquePointer?
        try gitCheck(git_reference_lookup(&ref, repo, "HEAD"))
        defer { git_reference_free(ref) }
        guard let target = git_reference_symbolic_target(ref) else {
            throw GitError(code: -1, message: "HEAD is detached; check out a branch to sync.")
        }
        return String(cString: target)
    }

    private func oid(forRef name: String) -> git_oid? {
        var oid = git_oid()
        return git_reference_name_to_id(&oid, repo, name) == 0 ? oid : nil
    }

    func oidsEqual(_ a: git_oid, _ b: git_oid) -> Bool {
        var a = a, b = b
        return git_oid_equal(&a, &b) != 0
    }

    private func remoteTrackingRef() throws -> String {
        let branch = try currentBranchRef()
        return "refs/remotes/origin/" + branch.dropFirst("refs/heads/".count)
    }

    /// True when the local branch has commits the remote-tracking branch does not point at.
    public func needsPush() throws -> Bool {
        guard let head = oid(forRef: "HEAD") else { return false }
        guard let remote = oid(forRef: try remoteTrackingRef()) else { return true }
        return !oidsEqual(head, remote)
    }

    // MARK: Committing

    /// Stages every addition, modification and deletion, returning the resulting tree id.
    private func stageAll() throws -> git_oid {
        var index: OpaquePointer?
        try gitCheck(git_repository_index(&index, repo))
        defer { git_index_free(index) }
        try gitCheck(git_index_add_all(index, nil, GIT_INDEX_ADD_DEFAULT.rawValue, nil, nil))
        try gitCheck(git_index_update_all(index, nil, nil, nil))
        try gitCheck(git_index_write(index))
        var tree = git_oid()
        try gitCheck(git_index_write_tree(&tree, index))
        return tree
    }

    private func treeOid(ofCommit oid: git_oid) throws -> git_oid {
        var oid = oid
        var commit: OpaquePointer?
        try gitCheck(git_commit_lookup(&commit, repo, &oid))
        defer { git_commit_free(commit) }
        return git_commit_tree_id(commit).pointee
    }

    private func commit(tree treeOid: git_oid, parents parentOids: [git_oid], message: String, author: GitAuthor) throws {
        var treeOid = treeOid
        var tree: OpaquePointer?
        try gitCheck(git_tree_lookup(&tree, repo, &treeOid))
        defer { git_tree_free(tree) }

        var signature: UnsafeMutablePointer<git_signature>?
        try gitCheck(git_signature_now(&signature, author.name, author.email))
        defer { git_signature_free(signature) }

        var parents: [OpaquePointer?] = []
        defer { parents.forEach { git_commit_free($0) } }
        for var oid in parentOids {
            var commit: OpaquePointer?
            try gitCheck(git_commit_lookup(&commit, repo, &oid))
            parents.append(commit)
        }

        var newOid = git_oid()
        try gitCheck(
            git_commit_create(&newOid, repo, "HEAD", signature, signature, nil, message, tree, parents.count, &parents),
            "Commit failed"
        )
    }

    /// Refuses to continue while an earlier update is unfinished (a recorded one, or a merge started by an
    /// older version or another tool).
    func requireIdleRepository() throws {
        var index: OpaquePointer?
        try gitCheck(git_repository_index(&index, repo))
        defer { git_index_free(index) }
        try gitCheck(git_index_read(index, 0))
        guard git_repository_state(repo) == GIT_REPOSITORY_STATE_NONE.rawValue,
              git_index_has_conflicts(index) == 0, try readPending() == nil else {
            throw SyncPaused(reason: "An earlier update didn't finish.")
        }
    }

    /// Commits everything in the working tree. Returns false when there was nothing to commit.
    @discardableResult
    public func commitAll(message: String, author: GitAuthor) throws -> Bool {
        try requireIdleRepository()
        let tree = try stageAll()
        if let head = oid(forRef: "HEAD") {
            if oidsEqual(try treeOid(ofCommit: head), tree) { return false }
            try commit(tree: tree, parents: [head], message: message, author: author)
        } else {
            var index: OpaquePointer?
            try gitCheck(git_repository_index(&index, repo))
            defer { git_index_free(index) }
            guard git_index_entrycount(index) > 0 else { return false }
            try commit(tree: tree, parents: [], message: message, author: author)
        }
        return true
    }

    /// Number of files that differ from the last commit.
    public func changeCount() -> Int {
        var options = git_status_options()
        git_status_options_init(&options, UInt32(GIT_STATUS_OPTIONS_VERSION))
        options.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
        options.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED.rawValue | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS.rawValue
        var list: OpaquePointer?
        guard git_status_list_new(&list, repo, &options) == 0 else { return 0 }
        defer { git_status_list_free(list) }
        return git_status_list_entrycount(list)
    }

    // MARK: Network

    private func withNetworkRemote<T>(
        approvedRemote: GitRemoteEndpoints,
        _ action: (OpaquePointer, GitRemoteEndpoints) throws -> T
    ) throws -> T {
        guard let result = try withOrigin({ remote in
            let endpoints = try Self.prepare(remote)
            try endpoints.requireApproval(endpoints == approvedRemote)
            return try action(remote, endpoints)
        }) else { throw JetError("No remote configured.") }
        return result
    }

    public func fetch(credentials: GitCredentials?, approvedRemote: GitRemoteEndpoints) throws {
        try withNetworkRemote(approvedRemote: approvedRemote) { remote, endpoints in
            var options = git_fetch_options()
            git_fetch_options_init(&options, UInt32(GIT_FETCH_OPTIONS_VERSION))
            let box = CallbackBox(credentials, endpoint: endpoints.fetch)
            options.callbacks = box.callbacks
            options.follow_redirects = box.redirects
            try withExtendedLifetime(box) {
                _ = try gitCheck(git_remote_fetch(remote, nil, &options, nil), "Fetch failed")
            }
        }
    }

    public func push(credentials: GitCredentials?, approvedRemote: GitRemoteEndpoints) throws {
        let branch = try currentBranchRef()
        try withNetworkRemote(approvedRemote: approvedRemote) { remote, endpoints in
            var options = git_push_options()
            git_push_options_init(&options, UInt32(GIT_PUSH_OPTIONS_VERSION))
            let box = CallbackBox(credentials, endpoint: endpoints.push)
            options.callbacks = box.callbacks
            options.callbacks.push_update_reference = pushUpdateCallback
            options.follow_redirects = box.redirects

            let refspec = strdup("\(branch):\(branch)")
            defer { free(refspec) }
            var array = git_strarray(strings: nil, count: 1)
            var refspecPointer = refspec
            let code = withExtendedLifetime(box) {
                withUnsafeMutablePointer(to: &refspecPointer) { pointer in
                    array.strings = pointer
                    return git_remote_push(remote, &array, &options)
                }
            }
            try gitCheck(code, "Push failed")
            if let rejected = box.pushError {
                throw GitError(code: GIT_ENONFASTFORWARD.rawValue, message: "Push rejected: \(rejected)")
            }
        }
    }

    // MARK: Merging

    /// Brings the fetched remote branch into the local one. Expects a clean (fully committed) working tree.
    public func integrateRemote(
        author: GitAuthor,
        message: String,
        conflictSuffix: String,
        resolver: (MergeConflict) -> ConflictResolution
    ) throws -> MergeOutcome {
        try requireIdleRepository()
        let branchRef = try currentBranchRef()
        guard var theirOid = oid(forRef: try remoteTrackingRef()) else { return .nothingToMerge }

        var annotated: OpaquePointer?
        try gitCheck(git_annotated_commit_lookup(&annotated, repo, &theirOid))
        defer { git_annotated_commit_free(annotated) }
        var heads: [OpaquePointer?] = [annotated]

        var analysis = git_merge_analysis_t(rawValue: 0)
        var preference = git_merge_preference_t(rawValue: 0)
        try gitCheck(git_merge_analysis(&analysis, &preference, repo, &heads, 1))

        if analysis.rawValue & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue != 0 {
            return .upToDate
        }

        let canFastForward = analysis.rawValue
            & (GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue | GIT_MERGE_ANALYSIS_UNBORN.rawValue) != 0
        if canFastForward {
            var target: OpaquePointer?
            try gitCheck(git_object_lookup(&target, repo, &theirOid, GIT_OBJECT_COMMIT))
            defer { git_object_free(target) }
            var checkout = git_checkout_options()
            git_checkout_options_init(&checkout, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            checkout.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_RECREATE_MISSING.rawValue
            try gitCheck(git_checkout_tree(repo, target, &checkout), "Could not update files")
            var newRef: OpaquePointer?
            try gitCheck(git_reference_create(&newRef, repo, branchRef, &theirOid, 1, "jet: fast-forward"))
            git_reference_free(newRef)
            return .fastForward
        }

        guard let headOid = oid(forRef: "HEAD") else { return .nothingToMerge }

        var mergeOptions = git_merge_options()
        git_merge_options_init(&mergeOptions, UInt32(GIT_MERGE_OPTIONS_VERSION))
        var checkout = git_checkout_options()
        git_checkout_options_init(&checkout, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        checkout.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_ALLOW_CONFLICTS.rawValue
        try gitCheck(git_merge(repo, &heads, 1, &mergeOptions, &checkout), "Merge failed")
        // Keep MERGE_HEAD on failure, even when the index has already been resolved.
        var index: OpaquePointer?
        try gitCheck(git_repository_index(&index, repo))
        defer { git_index_free(index) }

        var conflicts: [MergeConflict] = []
        if git_index_has_conflicts(index) != 0 {
            var iterator: OpaquePointer?
            try gitCheck(git_index_conflict_iterator_new(&iterator, index))
            defer { git_index_conflict_iterator_free(iterator) }
            var ancestor: UnsafePointer<git_index_entry>?
            var ours: UnsafePointer<git_index_entry>?
            var theirs: UnsafePointer<git_index_entry>?
            while true {
                let code = git_index_conflict_next(&ancestor, &ours, &theirs, iterator)
                if code == GIT_ITEROVER.rawValue { break }
                try gitCheck(code)
                guard ![ancestor, ours, theirs].contains(where: { $0?.pointee.mode == GIT_FILEMODE_COMMIT.rawValue }) else {
                    throw JetError("A submodule has a merge conflict. Resolve or abort the Git merge before syncing again.")
                }
                guard let entry = ours ?? theirs ?? ancestor, let cPath = entry.pointee.path else {
                    throw JetError("Git returned a merge conflict without a path.")
                }
                conflicts.append(MergeConflict(
                    path: String(cString: cPath),
                    base: try blobData(ancestor),
                    ours: try blobData(ours),
                    theirs: try blobData(theirs)
                ))
            }
        }

        let root = URL(fileURLWithPath: path)
        for conflict in conflicts {
            let fileURL = try root.vaultFile(conflict.path, allowHidden: true)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch (conflict.ours, conflict.theirs) {
            case let (ours?, theirs?):
                switch resolver(conflict) {
                case .write(let merged):
                    try merged.write(to: fileURL, options: .atomic)
                case .keepBoth:
                    try ours.write(to: fileURL, options: .atomic)
                    let ext = fileURL.pathExtension
                    let base = fileURL.deletingPathExtension().lastPathComponent
                    var number = 1
                    while true {
                        let suffix = conflictSuffix + (number == 1 ? "" : " \(number)")
                        let name = "\(base) (\(suffix))" + (ext.isEmpty ? "" : ".\(ext)")
                        guard !name.contains("/") else { throw CocoaError(.fileWriteInvalidFileName) }
                        let parent = (conflict.path as NSString).deletingLastPathComponent
                        let copy = try root.vaultFile(parent.isEmpty ? name : parent + "/" + name, allowHidden: true)
                        do {
                            try theirs.write(to: copy, options: .withoutOverwriting)
                            break
                        } catch let error as CocoaError where error.code == .fileWriteFileExists {
                            number += 1
                        }
                    }
                }
            case let (ours?, nil):
                // Deleted remotely, edited here: the edit wins.
                try ours.write(to: fileURL, options: .atomic)
            case let (nil, theirs?):
                // Deleted here, edited remotely: the edit wins.
                try theirs.write(to: fileURL, options: .atomic)
            case (nil, nil):
                throw JetError("Git returned a merge conflict without either file.")
            }
            try gitCheck(git_index_conflict_remove(index, conflict.path))
        }

        let tree = try stageAll()
        try commit(tree: tree, parents: [headOid, theirOid], message: message, author: author)
        try gitCheck(git_repository_state_cleanup(repo), "Could not clear the completed Git merge")
        return .merged(conflicts: conflicts.map(\.path))
    }

    private func blobData(_ entry: UnsafePointer<git_index_entry>?) throws -> Data? {
        guard let entry else { return nil }
        var oid = entry.pointee.id
        var blob: OpaquePointer?
        try gitCheck(git_blob_lookup(&blob, repo, &oid), "Could not read a merge conflict version")
        defer { git_blob_free(blob) }
        guard let raw = git_blob_rawcontent(blob) else { return Data() }
        return Data(bytes: raw, count: Int(git_blob_rawsize(blob)))
    }
}
