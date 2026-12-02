import Foundation
@testable import JetKit

/// Redirect and credential behaviour against the loopback server: 127.0.0.1 and localhost count as different hosts.
func checkGitRedirects(work: URL, fixture: GitHTTPFixture, author: GitAuthor) {
    print("Git redirects and credentials")
    let creds = GitHTTPFixture.credentials
    func head(_ bare: URL) -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", bare.path, "rev-parse", "--verify", "-q", "refs/heads/main"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func seededClient(_ name: String, _ endpoints: GitRemoteEndpoints, commit: Bool) throws -> GitRepository {
        let dir = work.appendingPathComponent(name)
        let repo = try GitRepository.create(at: dir.path)
        try repo.setRemoteURL(endpoints.fetch.value, approvedRemote: endpoints)
        if commit {
            try Data("redirect\n".utf8).write(to: dir.appendingPathComponent("Note.md"))
            try repo.commitAll(message: "Seed", author: author)
        }
        return repo
    }
    func authOn(_ server: String, since: Int) throws -> (requests: Int, auth: Int) {
        let seen = try fixture.requests().dropFirst(since).filter { $0.server == server }
        return (seen.count, seen.filter(\.auth).count)
    }
    func awayRequests(since: Int) throws -> Int {
        try fixture.requests().dropFirst(since).filter { $0.server == "numeric" && $0.path.hasPrefix("/away/") }.count
    }
    // HTTP remotes refuse redirects in libgit2 ("cannot redirect from"); Jet's own host check says "redirected to a different host".
    func isRedirectRefusal(_ error: Error) -> Bool {
        let text = error.localizedDescription
        return text.contains("cannot redirect from") || text.contains("redirected to a different host")
    }

    do {
        let bare = work.appendingPathComponent("private-redirect.git")
        let direct = try fixture.makeRemote(bare)
        let seed = try seededClient("redirect-seed", direct, commit: true)
        try seed.push(credentials: creds, approvedRemote: direct)
        let tip = head(bare)
        expect(!tip.isEmpty, "authenticated push to a private repository succeeds")

        let anonymous = try seededClient("redirect-anon", direct, commit: false)
        do {
            try anonymous.fetch(credentials: nil, approvedRemote: direct)
            expect(false, "private repository refuses a fetch without credentials")
        } catch {
            expect(true, "private repository refuses a fetch without credentials")
        }

        let renamed = try fixture.renamedRemote("private-redirect.git")
        let fetchClient = try seededClient("redirect-fetch", renamed, commit: false)
        var mark = try fixture.requests().count
        do {
            try fetchClient.fetch(credentials: creds, approvedRemote: renamed)
            let fetched = work.appendingPathComponent("redirect-fetch")
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", fetched.path, "rev-parse", "--verify", "-q", "refs/remotes/origin/main"]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            expect(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == tip,
                   "fetch follows a same-host rename redirect with credentials")
        } catch {
            expect(false, "fetch follows a same-host rename redirect with credentials (\(error.localizedDescription))")
        }
        let renamedAuth = try authOn("numeric", since: mark).auth
        expect(renamedAuth > 0, "renamed repository received the Authorization header")

        let renamedPushBare = work.appendingPathComponent("private-rename-push.git")
        _ = try fixture.makeRemote(renamedPushBare)
        let renamedPush = try fixture.renamedRemote("private-rename-push.git")
        let pushClient = try seededClient("redirect-push", renamedPush, commit: true)
        do {
            try pushClient.push(credentials: creds, approvedRemote: renamedPush)
            expect(!head(renamedPushBare).isEmpty, "push follows a same-host rename redirect with credentials")
        } catch {
            expect(false, "push follows a same-host rename redirect with credentials (\(error.localizedDescription))")
        }

        let away = try fixture.movedAwayRemote("private-redirect.git")
        let awayFetch = try seededClient("redirect-away-fetch", away, commit: false)
        mark = try fixture.requests().count
        do {
            try awayFetch.fetch(credentials: creds, approvedRemote: away)
            expect(false, "fetch refuses a cross-host redirect")
        } catch {
            expect(isRedirectRefusal(error), "fetch refuses a cross-host redirect with the host-mismatch error (\(error.localizedDescription))")
        }
        let awayCount = try awayRequests(since: mark)
        expect(awayCount > 0, "cross-host fetch reached the redirecting /away/ endpoint")
        var other = try authOn("localhost", since: mark)
        expect(other.auth == 0, "cross-host fetch redirect never sends Authorization to the other host (\(other.requests) requests there)")

        let awayBare = work.appendingPathComponent("private-away-push.git")
        _ = try fixture.makeRemote(awayBare)
        let awayPushRemote = try fixture.movedAwayRemote("private-away-push.git")
        let awayPush = try seededClient("redirect-away-push", awayPushRemote, commit: true)
        mark = try fixture.requests().count
        do {
            try awayPush.push(credentials: creds, approvedRemote: awayPushRemote)
            expect(false, "push refuses a cross-host redirect")
        } catch {
            expect(isRedirectRefusal(error), "push refuses a cross-host redirect with the host-mismatch error (\(error.localizedDescription))")
        }
        let awayPushCount = try awayRequests(since: mark)
        expect(awayPushCount > 0, "cross-host push reached the redirecting /away/ endpoint")
        other = try authOn("localhost", since: mark)
        expect(other.auth == 0, "cross-host push redirect never sends Authorization to the other host (\(other.requests) requests there)")
        expect(head(awayBare).isEmpty, "cross-host push writes nothing")
    } catch {
        expect(false, "Git redirect checks threw: \(error.localizedDescription)")
    }
}

func checkGitSafety(work: URL, remote: GitRemoteEndpoints, author: GitAuthor) {
    checkGitRedirects(work: work, fixture: gitHTTP, author: author)
    checkGitHTTPSRedirects(work: work, fixture: gitHTTP, author: author)
    print("Git sync safety")
    func rejection(_ expected: String, _ label: String, _ action: () throws -> Void) {
        do {
            try action()
            expect(false, label)
        } catch {
            expect(error.localizedDescription.contains(expected), label)
        }
    }

    do {
        let clean = try GitRemoteURL("HTTPS://alice@example.com/notes.git")
        expect(clean.value == "https://example.com/notes.git", "HTTPS scheme is case-insensitive and username is stripped")
        for url in ["ssh://example.com/vault", "git@example.com:vault", "SSH://example.com/vault",
                    "file:///tmp/vault", "/tmp/vault", "ext::helper"] {
            rejection("HTTPS or HTTP", "unsupported remote refused (\(url))") { _ = try GitRemoteURL(url) }
        }
        for url in ["https:///vault", "https://"] {
            rejection("host", "missing host refused (\(url))") { _ = try GitRemoteURL(url) }
        }
        let ipv6 = try GitRemoteURL("https://[::1]/notes")
        expect(ipv6.host == "::1", "IPv6 host matches the transport's bracketless hostname")
        rejection("password", "URL with embedded password refused") {
            _ = try GitRemoteURL("https://alice:password@example.com/notes.git")
        }

        let vault = work.appendingPathComponent("unsafe-remotes")
        let repo = try GitRepository.create(at: vault.path)
        func config(_ key: String, _ value: String) {
            shell("-C", vault.path, "config", key, value)
        }
        config("remote.origin.url", "ssh://example.invalid/notes")
        rejection("HTTPS or HTTP", "configured SSH remote is refused before transport") {
            try GitRepository.open(at: vault.path).fetch(credentials: nil, approvedRemote: remote)
        }

        config("remote.origin.url", clean.value)
        config("url.ssh://example.invalid/.insteadOf", "https://example.com/")
        rejection("HTTPS or HTTP", "effective fetch URL is validated after insteadOf rewriting") {
            try GitRepository.open(at: vault.path).fetch(credentials: nil, approvedRemote: remote)
        }

        config("remote.origin.url", remote.fetch.value)
        config("url.ssh://example.invalid/.pushInsteadOf", remote.fetch.value)
        rejection("HTTPS or HTTP", "effective push URL is validated before fetching") {
            try GitRepository.open(at: vault.path).fetch(credentials: nil, approvedRemote: remote)
        }
        config("remote.origin.pushurl", "file:///tmp/notes")
        rejection("HTTPS or HTTP", "explicit push URL is also validated") {
            try GitRepository.open(at: vault.path).fetch(credentials: nil, approvedRemote: remote)
        }

        config("remote.origin.pushurl", remote.push.value)
        rejection("unencrypted HTTP", "HTTP sync requires consent") {
            _ = try SyncEngine.sync(vaultPath: vault.path, credentials: nil, author: author, deviceName: "test")
        }
        rejection("unencrypted HTTP", "HTTP clone requires consent") {
            _ = try GitRepository.clone(from: remote.fetch.value, to: vault.path, credentials: nil)
        }
        config("remote.origin.url", "https://example.invalid/notes")
        config("remote.origin.pushurl", "https://example.invalid/notes")
        rejection("Confirm the Git remote", "HTTPS sync requires an approved destination") {
            _ = try SyncEngine.sync(vaultPath: vault.path, credentials: nil, author: author, deviceName: "test")
        }
        rejection("Confirm the Git remote", "a changed origin cannot reuse prior approval") {
            try GitRepository.open(at: vault.path).fetch(credentials: nil, approvedRemote: remote)
        }
        expect(repo.changeCount() == 0, "refused remote checks leave the vault clean")

        try MainActor.assumeIsolated {
            let ref = VaultRef(name: "HTTP consent", location: vault.path)
            defer { UserDefaults.standard.removeObject(forKey: "vault.\(ref.id.uuidString).approvedRemotes") }
            let imported = VaultSession(ref: ref)
            expect(imported.syncSetupError?.contains("Confirm the Git remote") == true,
                   "opening an imported HTTPS vault pauses sync")
            shell("-C", vault.path, "config", "--unset", "remote.origin.pushurl")
            shell("-C", vault.path, "config", "--unset", "url.ssh://example.invalid/.pushInsteadOf")
            let endpoints = try imported.proposedRemote(remote.fetch.value)
            try imported.setRemote(remote.fetch.value, approvedRemote: endpoints)
            expect(VaultSession(ref: ref).syncSetupError == nil, "HTTP consent survives reopening the vault")
            config("remote.origin.url", remote.fetch.value + "-changed")
            expect(VaultSession(ref: ref).syncSetupError?.contains("unencrypted HTTP") == true,
                   "HTTP consent is tied to the approved URL")
        }
    } catch {
        expect(false, "Git safety checks threw: \(error.localizedDescription)")
    }

    do {
        let upstream = work.appendingPathComponent("merge-failure-upstream")
        let local = work.appendingPathComponent("merge-failure-local")
        let upstreamRepo = try GitRepository.create(at: upstream.path)
        for name in ["A.md", "B.md"] {
            try Data("base\n".utf8).write(to: upstream.appendingPathComponent(name))
        }
        try upstreamRepo.commitAll(message: "Base", author: author)
        shell("clone", upstream.path, local.path)
        let localRepo = try GitRepository.open(at: local.path)
        for name in ["A.md", "B.md"] {
            try Data("upstream\n".utf8).write(to: upstream.appendingPathComponent(name))
            try Data("local\n".utf8).write(to: local.appendingPathComponent(name))
        }
        try upstreamRepo.commitAll(message: "Remote edits", author: author)
        try localRepo.commitAll(message: "Local edits", author: author)
        shell("-C", local.path, "fetch", "origin")

        do {
            _ = try localRepo.integrateRemote(author: author, message: "Merge", conflictSuffix: "invalid/suffix") { _ in .keepBoth }
            expect(false, "invalid conflict copy path stops the merge")
        } catch {
            expect(fm.fileExists(atPath: local.appendingPathComponent(".git/MERGE_HEAD").path),
                   "failed merge retains Git merge state")
            expect(read(local.appendingPathComponent("B.md")).contains("<<<<<<<"),
                   "fixture leaves conflict markers in the working tree")
            rejection("Git operation is unfinished", "retry cannot commit conflict markers") {
                _ = try GitRepository.open(at: local.path).commitAll(message: "Retry", author: author)
            }
            expect(!fm.fileExists(atPath: local.appendingPathComponent("A (invalid").path),
                   "invalid conflict suffix creates no directory")
        }
    } catch {
        expect(false, "merge failure checks threw: \(error.localizedDescription)")
    }

    do {
        let outside = work.appendingPathComponent("escape-outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("secret.txt"))

        let worktreeVault = outside.appendingPathComponent("vault-worktree")
        _ = try GitRepository.create(at: worktreeVault.path)
        try Data("note\n".utf8).write(to: worktreeVault.appendingPathComponent("Note.md"))
        shell("-C", worktreeVault.path, "config", "core.worktree", "../..")
        rejection("outside the vault", "core.worktree vault is refused by sync") {
            _ = try SyncEngine.sync(vaultPath: worktreeVault.path, credentials: nil, author: author, deviceName: "t")
        }
        rejection("outside the vault", "core.worktree vault is refused by open") {
            _ = try GitRepository.open(at: worktreeVault.path)
        }
        expect(!fm.fileExists(atPath: worktreeVault.appendingPathComponent(".git/refs/heads/main").path),
               "core.worktree vault commits nothing")

        let realGit = outside.appendingPathComponent("real.git")
        let gitfileVault = outside.appendingPathComponent("vault-gitfile")
        try fm.createDirectory(at: gitfileVault, withIntermediateDirectories: true)
        _ = try GitRepository.create(at: outside.appendingPathComponent("gitfile-seed").path)
        try fm.moveItem(at: outside.appendingPathComponent("gitfile-seed/.git"), to: realGit)
        try Data("gitdir: \(realGit.path)\n".utf8).write(to: gitfileVault.appendingPathComponent(".git"))
        try Data("note\n".utf8).write(to: gitfileVault.appendingPathComponent("Note.md"))
        rejection("outside the vault", "gitfile vault is refused by sync") {
            _ = try SyncEngine.sync(vaultPath: gitfileVault.path, credentials: nil, author: author, deviceName: "t")
        }
        expect(!fm.fileExists(atPath: realGit.appendingPathComponent("refs/heads/main").path),
               "gitfile vault commits nothing")

        let normal = work.appendingPathComponent("escape-normal")
        try fm.createDirectory(at: normal, withIntermediateDirectories: true)
        try Data("note\n".utf8).write(to: normal.appendingPathComponent("Note.md"))
        let report = try SyncEngine.sync(vaultPath: normal.path, credentials: nil, author: author, deviceName: "t")
        expect(report.committed, "normal vault still commits")

        let bareVault = outside.appendingPathComponent("vault-bare")
        shell("init", "--bare", bareVault.path)
        func listing(_ root: URL) -> [String: Data] {
            var result: [String: Data] = [:]
            for case let url as URL in fm.enumerator(at: root, includingPropertiesForKeys: nil)! {
                var isDir: ObjCBool = false
                _ = fm.fileExists(atPath: url.path, isDirectory: &isDir)
                let key = String(url.path.dropFirst(root.path.count))
                result[key] = isDir.boolValue ? Data() : ((try? Data(contentsOf: url)) ?? Data())
            }
            return result
        }
        let before = listing(bareVault)
        rejection("outside the vault", "bare repository folder is refused by sync") {
            _ = try SyncEngine.sync(vaultPath: bareVault.path, credentials: nil, author: author, deviceName: "t")
        }
        expect(!fm.fileExists(atPath: bareVault.appendingPathComponent(".git").path), "bare repository folder gets no nested .git")
        expect(listing(bareVault) == before, "bare repository folder is left untouched")

        let empty = work.appendingPathComponent("escape-empty")
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        _ = try SyncEngine.sync(vaultPath: empty.path, credentials: nil, author: author, deviceName: "t")
        expect(fm.fileExists(atPath: empty.appendingPathComponent(".git").path), "empty folder is still initialized")
    } catch {
        expect(false, "vault escape checks threw: \(error.localizedDescription)")
    }
}
