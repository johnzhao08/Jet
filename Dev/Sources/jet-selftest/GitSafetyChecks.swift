import Foundation
@testable import JetKit

func checkGitSafety(work: URL, remote: GitRemoteEndpoints, author: GitAuthor) {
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
