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
    case merged(conflicts: [String], keptBoth: Set<String>)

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
        // Never decode lossily: a name that isn't valid text could end up naming a different branch.
        guard let name = String(bytes: cBytes(target), encoding: .utf8) else {
            throw SyncPaused(reason: "This vault's branch has a name Jet can't read.")
        }
        return name
    }

    func oid(forRef name: String) -> git_oid? {
        var oid = git_oid()
        return git_reference_name_to_id(&oid, repo, name) == 0 ? oid : nil
    }

    func oidsEqual(_ a: git_oid, _ b: git_oid) -> Bool {
        var a = a, b = b
        return git_oid_equal(&a, &b) != 0
    }

    /// Names are compared as exact bytes, because Swift's `String ==` treats NFC and NFD spellings as equal.
    func sameName(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// The remote-tracking name for a branch that was read once by the caller.
    func remoteTrackingRef(for branch: String) throws -> String {
        let prefix = Array("refs/heads/".utf8), bytes = Array(branch.utf8)
        guard bytes.count > prefix.count, bytes.starts(with: prefix) else {
            throw SyncPaused(reason: "This vault is on a branch Jet can't sync.")
        }
        return "refs/remotes/origin/" + String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)
    }

    /// True when the local branch has commits the remote-tracking branch does not point at.
    public func needsPush() throws -> Bool {
        let branch = try currentBranchRef()
        guard let head = oid(forRef: branch) else { return false }
        guard let remote = oid(forRef: try remoteTrackingRef(for: branch)) else { return true }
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
        try unstageNewIgnored(index)
        try gitCheck(git_index_write(index))
        var tree = git_oid()
        try gitCheck(git_index_write_tree(&tree, index))
        return tree
    }

    /// Jet never newly commits an ignored file: an index entry that is added relative to HEAD (including one
    /// replacing a directory) and ignored is dropped from the index. The file stays on disk. An ignored change
    /// of kind at a path HEAD has cannot be dropped (that would commit a deletion), so the sync pauses. Any read
    /// error stops the sync before the index is written; an unknown answer is never "not new".
    private func unstageNewIgnored(_ index: OpaquePointer?) throws {
        var head: OpaquePointer?
        var tip = git_oid()
        let code = git_reference_name_to_id(&tip, repo, "HEAD")
        if code != GIT_ENOTFOUND.rawValue && code != GIT_EUNBORNBRANCH.rawValue {
            try gitCheck(code)
            var treeId = try treeOid(ofCommit: tip)
            var lookup = git_tree_lookup(&head, repo, &treeId)
            #if DEBUG
            if GitRepository.failHeadTreeRead { lookup = -1 }
            #endif
            try gitCheck(lookup)
        }
        defer { git_tree_free(head) }
        var options = git_diff_options()
        git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
        options.flags = GIT_DIFF_INCLUDE_TYPECHANGE.rawValue
        var diff: OpaquePointer?
        try gitCheck(git_diff_tree_to_index(&diff, repo, head, index, &options))
        defer { git_diff_free(diff) }
        var drop: [String] = []
        for position in 0..<git_diff_num_deltas(diff) {
            guard let delta = git_diff_get_delta(diff, position)?.pointee,
                  delta.status == GIT_DELTA_ADDED || delta.status == GIT_DELTA_TYPECHANGE else { continue }
            var flag: Int32 = 0
            let path = String(cString: delta.new_file.path)
            guard try isIgnored(path, &flag) else { continue }
            if delta.status == GIT_DELTA_TYPECHANGE {
                throw SyncPaused(reason: "\(path) was changed into a different kind of item that this vault excludes from sync.")
            }
            drop.append(path)
        }
        for path in drop { try gitCheck(git_index_remove(index, path, 0)) }
    }

    func treeOid(ofCommit oid: git_oid) throws -> git_oid {
        var oid = oid
        var commit: OpaquePointer?
        try gitCheck(git_commit_lookup(&commit, repo, &oid))
        defer { git_commit_free(commit) }
        return git_commit_tree_id(commit).pointee
    }

    @discardableResult
    private func commit(
        tree treeOid: git_oid, parents parentOids: [git_oid], message: String, author: GitAuthor, updateRef: String? = "HEAD"
    ) throws -> git_oid {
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
            git_commit_create(&newOid, repo, updateRef, signature, signature, nil, message, tree, parents.count, &parents),
            "Commit failed"
        )
        return newOid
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

    private struct Side {
        var id: git_oid
        var mode: UInt32
        var isRegular: Bool { mode == 0o100644 || mode == 0o100755 }
    }

    private struct PendingConflict {
        var path: String
        var ancestor, ours, theirs: Side?
    }

    private func isDescendant(_ commit: git_oid, of ancestor: git_oid) throws -> Bool {
        var commit = commit, ancestor = ancestor
        return try gitCheck(git_graph_descendant_of(repo, &commit, &ancestor)) == 1
    }

    /// The target of a branch (nil before its first commit). A symbolic branch is not something Jet moves.
    func branchTip(_ name: String) throws -> git_oid? {
        var ref: OpaquePointer?
        let code = git_reference_lookup(&ref, repo, name)
        if code == GIT_ENOTFOUND.rawValue { return nil }
        try gitCheck(code)
        defer { git_reference_free(ref) }
        guard git_reference_type(ref) == GIT_REFERENCE_DIRECT, let target = git_reference_target(ref) else {
            throw SyncPaused(reason: "This vault's branch is set up in a way Jet can't update.")
        }
        return target.pointee
    }

    /// Identifies the next merge attempt (local tip and fetched tip), so a pause is remembered per situation.
    func integrationKey() throws -> String {
        let branch = try currentBranchRef()
        let tip = try branchTip(branch)
        let theirs = oid(forRef: try remoteTrackingRef(for: branch))
        return "m:\(tip.map(hexString) ?? "none")>\(theirs.map(hexString) ?? "none")"
    }

    /// Brings the fetched remote branch into the local one. Expects a clean (fully committed) working tree.
    /// The merge is computed in memory, then written with a safe checkout; the branch moves last.
    public func integrateRemote(
        author: GitAuthor,
        message: String,
        conflictSuffix: String,
        resolver: (MergeConflict) -> ConflictResolution
    ) throws -> MergeOutcome {
        try requireIdleRepository()
        let branch = try currentBranchRef()
        let tip = try branchTip(branch)
        guard let theirs = oid(forRef: try remoteTrackingRef(for: branch)) else { return .nothingToMerge }

        if let tip {
            let ahead = try isDescendant(tip, of: theirs)
            if oidsEqual(tip, theirs) || ahead { return .upToDate }
        }
        if let tip, !(try isDescendant(theirs, of: tip)) {
            let merged = try mergeCommit(
                ours: tip, theirs: theirs, author: author, message: message,
                conflictSuffix: conflictSuffix, resolver: resolver)
            let kept = try applyUpdate(branch: branch, old: tip, target: merged.commit, isRetry: false,
                                       conflictSuffix: conflictSuffix, keptBoth: Array(merged.keptBoth))
            return .merged(conflicts: merged.conflicts, keptBoth: merged.keptBoth.union(kept))
        }
        _ = try applyUpdate(branch: branch, old: tip, target: theirs, isRetry: false, conflictSuffix: conflictSuffix)
        return .fastForward
    }

    /// Merges in memory: nothing on disk and no ref changes. Returns the new merge commit.
    private func mergeCommit(
        ours tip: git_oid, theirs: git_oid, author: GitAuthor, message: String,
        conflictSuffix: String, resolver: (MergeConflict) -> ConflictResolution
    ) throws -> (commit: git_oid, conflicts: [String], keptBoth: Set<String>) {
        var tip = tip, theirs = theirs
        var ourCommit: OpaquePointer?, theirCommit: OpaquePointer?
        try gitCheck(git_commit_lookup(&ourCommit, repo, &tip))
        defer { git_commit_free(ourCommit) }
        try gitCheck(git_commit_lookup(&theirCommit, repo, &theirs))
        defer { git_commit_free(theirCommit) }

        var options = git_merge_options()
        try gitCheck(git_merge_options_init(&options, UInt32(GIT_MERGE_OPTIONS_VERSION)))
        options.flags = 0 // no rename detection: conflicts are same-path triples
        var index: OpaquePointer?
        try gitCheck(git_merge_commits(&index, repo, ourCommit, theirCommit, &options), "Merge failed")
        defer { git_index_free(index) }

        func side(_ entry: UnsafePointer<git_index_entry>?) -> Side? {
            entry.map { Side(id: $0.pointee.id, mode: $0.pointee.mode) }
        }
        var conflicts: [PendingConflict] = []
        if git_index_has_conflicts(index) != 0 {
            var iterator: OpaquePointer?
            try gitCheck(git_index_conflict_iterator_new(&iterator, index))
            defer { git_index_conflict_iterator_free(iterator) }
            var ancestor: UnsafePointer<git_index_entry>?, ours: UnsafePointer<git_index_entry>?
            var theirsEntry: UnsafePointer<git_index_entry>?
            while true {
                let code = git_index_conflict_next(&ancestor, &ours, &theirsEntry, iterator)
                if code == GIT_ITEROVER.rawValue { break }
                try gitCheck(code)
                guard let entry = ours ?? theirsEntry ?? ancestor, let cPath = entry.pointee.path,
                      let path = String(bytes: cBytes(cPath), encoding: .utf8) else {
                    throw SyncPaused(reason: "A note has a name Jet can't read, so its changes can't be combined.")
                }
                conflicts.append(PendingConflict(path: path, ancestor: side(ancestor), ours: side(ours), theirs: side(theirsEntry)))
            }
        }

        // Names a copy may never take: every path and folder in the merge result, and earlier copies.
        var reserved = Set<[UInt8]>()
        for i in 0..<git_index_entrycount(index) {
            if let path = git_index_get_byindex(index, i)?.pointee.path { Self.reserve(cBytes(path), in: &reserved) }
        }

        /// `git_index_add` silently drops a file that shares a name with a folder, so refuse that up front.
        func put(_ path: String, _ side: Side) throws {
            var prefix = ""
            for part in path.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
                prefix += (prefix.isEmpty ? "" : "/") + part
                if git_index_get_bypath(index, prefix, 0) != nil { throw Self.nameClash }
            }
            var position = 0
            if git_index_find_prefix(&position, index, path + "/") == 0 { throw Self.nameClash }
            var entry = git_index_entry()
            entry.mode = side.mode
            entry.id = side.id
            try path.withCString { cPath in
                entry.path = cPath
                try gitCheck(git_index_add(index, &entry))
            }
        }
        func copyPath(for path: String) throws -> String {
            try chooseCopyPath(for: path, conflictSuffix: conflictSuffix, reserved: &reserved)
        }

        var resolved: [String] = []
        var keptBoth = Set<String>()
        for conflict in conflicts {
            guard [conflict.ancestor, conflict.ours, conflict.theirs].allSatisfy({ $0?.isRegular ?? true }) else {
                throw SyncPaused(reason: "A link or folder changed on two devices, so its changes can't be combined.")
            }
            try gitCheck(git_index_conflict_remove(index, conflict.path))
            switch (conflict.ours, conflict.theirs) {
            case let (ours?, theirs?):
                let request = MergeConflict(
                    path: conflict.path, base: try blobData(conflict.ancestor), ours: try blobData(ours), theirs: try blobData(theirs))
                switch resolver(request) {
                case .write(let data):
                    var id = git_oid()
                    _ = try data.withUnsafeBytes { try gitCheck(git_blob_create_from_buffer(&id, repo, $0.baseAddress, $0.count)) }
                    try put(conflict.path, Side(id: id, mode: ours.mode))
                case .keepBoth:
                    try put(conflict.path, ours)
                    try put(try copyPath(for: conflict.path), theirs)
                    keptBoth.insert(conflict.path)
                }
            case let (ours?, nil): try put(conflict.path, ours) // deleted remotely, edited here: the edit wins
            case let (nil, theirs?): try put(conflict.path, theirs) // deleted here, edited remotely: the edit wins
            case (nil, nil): throw SyncPaused(reason: "A note has changes Jet can't combine.")
            }
            resolved.append(conflict.path)
        }
        guard git_index_has_conflicts(index) == 0 else { throw SyncPaused(reason: "Some changes can't be combined.") }

        var tree = git_oid()
        try gitCheck(git_index_write_tree_to(&tree, index, repo))
        let merged = try commit(tree: tree, parents: [tip, theirs], message: message, author: author, updateRef: nil)
        return (merged, resolved, keptBoth)
    }

    /// Marks a path and every folder above it as taken (compared the way a case-insensitive filesystem would).
    static func reserve(_ path: [UInt8], in reserved: inout Set<[UInt8]>) {
        var prefix: [UInt8] = []
        for part in path.split(separator: 0x2F, omittingEmptySubsequences: false) {
            if !prefix.isEmpty { prefix.append(0x2F) }
            prefix += part
            reserved.insert(foldKey(prefix))
        }
    }

    /// The name for the second version of a note kept on two devices: beside the original, `(conflict ...)`, at
    /// most 255 bytes a name, never an existing, reserved or ignored name. The one place copies get their names.
    func chooseCopyPath(for path: String, conflictSuffix: String, reserved: inout Set<[UInt8]>) throws -> String {
        let root = URL(fileURLWithPath: self.path)
        let name = (path as NSString).lastPathComponent
        let folder = (path as NSString).deletingLastPathComponent
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let unusable = SyncPaused(reason: "Jet couldn't name the copy of a note.")
        var limit = 255 // bytes in one name; shrinks if the whole path turns out to be too long
        for number in 1...1000 {
            let suffix = conflictSuffix + (number == 1 ? "" : " \(number)")
            let tail = " (\(suffix))" + (ext.isEmpty ? "" : ".\(ext)")
            while true {
                var room = limit - tail.utf8.count
                guard room >= 1 else { throw unusable }
                var kept = ""
                for scalar in base.unicodeScalars {
                    let size = String(scalar).utf8.count
                    guard size <= room else { break }
                    kept.unicodeScalars.append(scalar)
                    room -= size
                }
                let copyName = (kept.isEmpty ? "Note" : kept) + tail
                guard !copyName.contains("/") else { throw unusable }
                let full = folder.isEmpty ? copyName : folder + "/" + copyName
                var info = stat()
                if lstat(root.appendingPathComponent(full).path, &info) == 0 {
                    // taken: try the next number
                } else if errno == ENOENT {
                    var ignored: Int32 = 0
                    if !reserved.contains(foldKey(Array(full.utf8))), !(try isIgnored(full, &ignored)) {
                        Self.reserve(Array(full.utf8), in: &reserved)
                        return full
                    }
                } else if errno == ENAMETOOLONG, limit > 32 {
                    limit /= 2
                    continue
                } else {
                    throw SyncPaused(reason: "A folder in this vault can't be read, so Jet couldn't keep both versions of a note.")
                }
                break
            }
        }
        throw unusable
    }

    private static let nameClash = SyncPaused(reason: "A note and a folder have the same name on two devices.")

    private func blobData(_ side: Side?) throws -> Data? { try side.map { try blobBytes($0.id) } }
}
