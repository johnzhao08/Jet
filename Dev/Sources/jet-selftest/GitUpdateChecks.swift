import Foundation
@testable import JetKit
import libgit2

/// Runs /usr/bin/git in `dir` and asserts its exit status (default 0). Returns trimmed output.
@discardableResult
func git(_ dir: URL, _ args: String..., status: Int32 = 0) -> String { gitRun(dir, args, status: status) }

@discardableResult
private func gitRun(_ dir: URL, _ args: [String], input: Data? = nil, status: Int32 = 0) -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", dir.path, "-c", "user.name=Self Test", "-c", "user.email=selftest@jet.local",
                         "-c", "core.ignorecase=false", "-c", "core.precomposeunicode=false",
                         "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"] + args
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let stdin = Pipe()
    process.standardInput = input == nil ? FileHandle.nullDevice : stdin
    do { try process.run() } catch {
        expect(false, "git \(args.joined(separator: " ")) could not start")
        return ""
    }
    if let input {
        stdin.fileHandleForWriting.write(input)
        try? stdin.fileHandleForWriting.close()
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationStatus != status {
        expect(false, "git \(args.joined(separator: " ")) exited \(process.terminationStatus), wanted \(status)")
    }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// One shared remote, one vault ("b") that updates from it, and a scratch clone that publishes changes to it.
private final class Rig {
    typealias Put = (path: String, text: String, mode: String)
    let work: URL, name: String, bare: URL, remote: GitRemoteEndpoints, author: GitAuthor
    var b: URL
    var scratches = 0

    static func put(_ path: String, _ text: String = "", mode: String = "100644") -> Put { (path, text, mode) }

    /// Creates the remote with `seed` already published. `clone: false` leaves vault b as an empty new vault.
    init(_ name: String, _ work: URL, _ author: GitAuthor, seed: [Put], clone: Bool = true) throws {
        self.name = name
        self.work = work
        self.author = author
        bare = work.appendingPathComponent("\(name).git")
        remote = try gitHTTP.makeRemote(bare)
        b = work.appendingPathComponent("\(name)-b")
        try advance(seed)
        if clone {
            _ = try GitRepository.clone(from: remote.fetch.value, to: b.path, credentials: nil, allowHTTP: true)
        } else {
            try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
            try GitRepository.create(at: b.path).setRemoteURL(remote.fetch.value, approvedRemote: remote)
        }
    }

    /// Publishes a commit from a scratch clone using plumbing, so any tree is possible (odd names, links, gitlinks).
    func advance(_ puts: [Put] = [], remove: [String] = []) throws {
        scratches += 1
        let scratch = work.appendingPathComponent("\(name)-c\(scratches)")
        git(work, "clone", "-q", bare.path, scratch.path)
        // Paths go in on stdin as raw bytes: Process arguments are re-normalized and would merge NFC and NFD names.
        var index = Data()
        for item in puts {
            var sha = String(repeating: "1", count: 40) // a gitlink needs no object
            if item.mode != "160000" {
                let blob = work.appendingPathComponent("\(name)-blob")
                try Data(item.text.utf8).write(to: blob)
                sha = git(scratch, "hash-object", "-w", blob.path)
            }
            index.append(Data("\(item.mode) \(sha)\t\(item.path)\n".utf8))
        }
        if !index.isEmpty { gitRun(scratch, ["update-index", "--add", "--index-info"], input: index) }
        for path in remove { git(scratch, "update-index", "--force-remove", path) }
        git(scratch, "commit", "-q", "-m", "advance \(scratches)")
        git(scratch, "push", "-q", "origin", "HEAD:refs/heads/main")
    }

    func sync(_ dir: URL? = nil, manual: Bool = true) throws -> SyncReport {
        try SyncEngine.sync(vaultPath: (dir ?? b).path, credentials: nil, author: author, deviceName: "b",
                            approvedRemote: remote, userInitiated: manual)
    }

    /// Fetch and integrate without committing local work first.
    func integrate() throws -> MergeOutcome {
        let repo = try GitRepository.open(at: b.path)
        try repo.fetch(credentials: nil, approvedRemote: remote)
        return try repo.integrateRemote(author: author, message: "Merge", conflictSuffix: "conflict test", resolver: SyncEngine.resolve)
    }

    func file(_ path: String) -> URL { b.appendingPathComponent(path) }
    var record: URL { b.appendingPathComponent(".git/jet-pending-update") }
    var hasRecord: Bool { FileManager.default.fileExists(atPath: record.path) }
    var listing: [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: b.path)) ?? []).filter { !$0.hasPrefix(".git") }.sorted() }
    func write(_ path: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: file(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file(path))
    }
}

private func pauseReason(_ body: () throws -> Void) -> String? {
    do { try body() } catch let error as SyncPaused { return error.reason } catch { print("    other error: \(error)") }
    return nil
}

private func interrupted(_ body: () throws -> Void) -> Bool {
    do { try body() } catch is SyncInterrupted { return true } catch {}
    return false
}

private func scenario(_ title: String, _ body: () throws -> Void) {
    print(title)
    do { try body() } catch { expect(false, "\(title) threw: \(error.localizedDescription)") }
}

private let baseSeed = [Rig.put("Note.md", "base\n"), Rig.put("zz/Keep.md", "keep\n"), Rig.put("zz/Zed.md", "zed base\n")]
private let incoming = [Rig.put("Note.md", "from remote\n"), Rig.put("zz/New.md", "new\n"), Rig.put("zz/Zed.md", "zed from remote\n")]

/// Runs async main-actor work from synchronous test code by turning the run loop.
@MainActor
private func awaitMain(_ operation: @escaping @MainActor () async -> Void) {
    var done = false
    Task { @MainActor in
        await operation()
        done = true
    }
    while !done { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05)) }
}

@MainActor
func checkGitUpdates(work: URL, author: GitAuthor) {
    print("Git updates finish forward")
    let fm = FileManager.default
    func makeRig(_ name: String, seed: [Rig.Put] = baseSeed, clone: Bool = true) throws -> Rig {
        try Rig(name, work, author, seed: seed, clone: clone)
    }
    /// Brings a vault to "Note.md written, zz/New.md failed, zz/Zed.md not yet written".
    func interruptedRig(_ name: String) throws -> Rig {
        let rig = try makeRig(name)
        try rig.advance(incoming)
        chmod(rig.file("zz").path, 0o555)
        expect(interrupted { _ = try rig.sync() }, "\(name): the failed update reports it was interrupted")
        chmod(rig.file("zz").path, 0o755)
        expect(rig.hasRecord && rig.file("Note.md").contents == "from remote\n" && !fm.fileExists(atPath: rig.file("zz/New.md").path)
               && rig.file("zz/Zed.md").contents == "zed base\n", "\(name): partway state keeps a record")
        return rig
    }

    scenario("1. Failure partway is finished by the next sync") {
        let rig = try makeRig("ff1")
        try rig.advance(incoming)
        try rig.write("Other.md", "local\n")
        chmod(rig.file("zz").path, 0o555)
        let ref = VaultRef(name: "ff1", location: rig.b.path)
        defer { UserDefaults.standard.removeObject(forKey: "vault.\(ref.id.uuidString).approvedRemotes") }
        let session = VaultSession(ref: ref)
        try session.setRemote(rig.remote.fetch.value, approvedRemote: rig.remote)
        awaitMain { await session.sync(author: author, userInitiated: true) }
        chmod(rig.file("zz").path, 0o755)
        expect(session.lastSync == nil && session.syncNotice == SyncInterrupted.notice, "interrupted: notice shown, lastSync unchanged")
        expect(rig.hasRecord && rig.file("Note.md").contents == "from remote\n", "interrupted: record kept, written file stays")
        expect(pauseReason { try GitRepository.open(at: rig.b.path).commitAll(message: "x", author: author) } != nil,
               "committing is refused while the record exists")
        let report = try rig.sync()
        expect(report.pushed && !rig.hasRecord, "next sync finishes the update and pushes the local edit")
        expect(rig.file("zz/New.md").contents == "new\n", "the missing file is written")
        let other = work.appendingPathComponent("ff1-other")
        _ = try GitRepository.clone(from: rig.remote.fetch.value, to: other.path, credentials: nil, allowHTTP: true)
        expect(other.appendingPathComponent("Other.md").contents == "local\n" && other.appendingPathComponent("zz/New.md").contents == "new\n",
               "the other device gets everything")
    }

    scenario("2. A half-written file is overwritten by the retry") {
        let rig = try interruptedRig("ff2")
        try rig.write("Note.md", "from")
        let report = try rig.sync()
        expect(rig.file("Note.md").contents == "from remote\n" && report.notice == nil, "half-written file completed, no copy")
        expect(rig.listing.allSatisfy { !$0.contains("(conflict") }, "no conflict copy exists")
    }

    for victim in ["Note.md", "zz/Zed.md"] {
        scenario("3. Outside edit to \(victim) during the failure window") {
            let rig = try interruptedRig("ff3-" + (victim.hasPrefix("zz") ? "unwritten" : "written"))
            try rig.write(victim, "mine\n")
            let report = try rig.sync()
            let copies = rig.listing.filter { $0.contains("(conflict") }
            expect(rig.file(victim).contents == "mine\n", "the edit is never overwritten")
            expect(copies.count == 1 && rig.file(copies[0]).contents == (victim == "Note.md" ? "from remote\n" : "zed from remote\n"),
                   "the incoming version is saved as a copy")
            expect(report.notice == "1 note was edited on two devices. Both versions were kept.", "the notice says 1")
            expect(git(rig.b, "show", "HEAD:\(victim)") == "mine", "the edit is committed afterwards")
        }
    }

    scenario("4. Branch move failing leaves files alone; retry moves the ref") {
        let rig = try makeRig("ff4")
        try rig.advance(incoming)
        GitRepository.beforeRefMove = { throw JetError("injected") }
        defer { GitRepository.beforeRefMove = nil }
        expect(interrupted { _ = try rig.sync() } && rig.hasRecord, "failure before the branch moves is an interruption")
        GitRepository.beforeRefMove = nil
        let note = rig.file("Note.md")
        let before = try fm.attributesOfItem(atPath: note.path)[.modificationDate] as? Date
        _ = try rig.sync()
        let after = try fm.attributesOfItem(atPath: note.path)[.modificationDate] as? Date
        expect(after == before, "retry leaves written files untouched")
        expect(!rig.hasRecord && git(rig.b, "rev-parse", "HEAD") == git(rig.bare, "rev-parse", "refs/heads/main"), "retry moves the branch")
    }

    // Cases 5, 6, 7 (added), 8: pause with a plain reason, local files intact, no record.
    let outside = work.appendingPathComponent("ff6-outside.txt")
    let pauseCases: [(String, [Rig.Put], [Rig.Put], (Rig) throws -> Void, String, (Rig) -> Bool)] = [
        ("5. An ignored file at an incoming path", baseSeed + [Rig.put(".gitignore", "Private.md\n")], [Rig.put("Private.md", "theirs\n")],
         { try $0.write("Private.md", "mine\n") }, "excluded from sync", { $0.file("Private.md").contents == "mine\n" }),
        ("6. A hard-linked file", baseSeed, incoming,
         { try Data("base\n".utf8).write(to: outside); try fm.removeItem(at: $0.file("Note.md")); try fm.linkItem(at: outside, to: $0.file("Note.md")) },
         "linked", { _ in outside.contents == "base\n" }),
        ("7. An added gitlink", baseSeed, [Rig.put("sub", "", mode: "160000")], { _ in }, "submodule", { !fm.fileExists(atPath: $0.file("sub").path) }),
        ("8. An incoming symlink", baseSeed, [Rig.put("Link.md", "Note.md", mode: "120000")], { _ in }, "link",
         { !fm.fileExists(atPath: $0.file("Link.md").path) }),
    ]
    for (index, (title, base, update, local, reason, intact)) in pauseCases.enumerated() {
        scenario("\(title) pauses") {
            let rig = try makeRig("ff5-\(index)", seed: base)
            try local(rig)
            try rig.advance(update)
            expect(pauseReason { _ = try rig.sync() }?.contains(reason) == true && intact(rig) && !rig.hasRecord, "paused, local files intact, no record")
        }
    }

    scenario("7b. Removing a gitlink pauses and leaves its populated folder") {
        let rig = try makeRig("ff7b", seed: baseSeed + [Rig.put("sub", "", mode: "160000")])
        try rig.write("sub/keep.txt", "precious\n")
        try rig.advance(remove: ["sub"])
        expect(pauseReason { _ = try rig.integrate() }?.contains("submodule") == true && rig.file("sub/keep.txt").contents == "precious\n", "paused, folder intact")
    }

    let filterCases: [(String, [Rig.Put], [Rig.Put], String?, String)] = [
        ("incoming .gitattributes", baseSeed, [Rig.put(".gitattributes", "* -text\n")], nil, "settings file"),
        ("filter in the current tree", baseSeed + [Rig.put(".gitattributes", "*.md filter=x\n")], [Rig.put("Note.md", "x\n")], nil, "line-ending"),
        ("eol=crlf in the tree", baseSeed + [Rig.put(".gitattributes", "*.md text eol=crlf\n")], [Rig.put("Note.md", "x\n")], nil, "line-ending"),
        ("core.autocrlf=true", baseSeed, [Rig.put("Note.md", "x\n")], "core.autocrlf", "line-ending"),
    ]
    for (index, (title, base, update, config, reason)) in filterCases.enumerated() {
        scenario("9. Filters: \(title)") {
            let rig = try makeRig("ff9-\(index)", seed: base)
            if let config { git(rig.b, "config", config, "true") }
            try rig.advance(update)
            let before = rig.listing
            expect(pauseReason { _ = try rig.integrate() }?.contains(reason) == true && rig.listing == before && !rig.hasRecord,
                   "paused, nothing written")
        }
    }

    let nameCases: [(String, [Rig.Put], [String])] = [
        ("NFC and NFD spellings", [Rig.put("\u{e9}.md", "a\n"), Rig.put("e\u{301}.md", "b\n")], []),
        ("names differing in case", [Rig.put("Case.md", "a\n"), Rig.put("case.md", "b\n")], []),
        ("a case-only rename", [Rig.put("note.md", "base\n")], ["Note.md"]),
    ]
    for (index, (title, puts, removing)) in nameCases.enumerated() {
        scenario("10. Names: \(title)") {
            let rig = try makeRig("ff10-\(index)")
            try rig.advance(puts, remove: removing)
            let before = rig.listing
            expect(pauseReason { _ = try rig.integrate() }?.contains("capital letters or accents") == true && rig.listing == before && rig.file("Note.md").contents == "base\n",
                   "paused, nothing written")
        }
    }

    scenario("11. The branch moving under us") {
        let rig = try makeRig("ff11a")
        try rig.advance(incoming)
        let start = git(rig.b, "rev-parse", "HEAD")
        GitRepository.beforeRefMove = {
            let tree = git(rig.b, "rev-parse", "HEAD^{tree}")
            git(rig.b, "update-ref", "refs/heads/main", git(rig.b, "commit-tree", tree, "-p", start, "-m", "other app"))
        }
        defer { GitRepository.beforeRefMove = nil }
        expect(interrupted { _ = try rig.sync() }, "a branch that moved makes the update stop")
        GitRepository.beforeRefMove = nil
        expect(pauseReason { _ = try rig.sync() }?.contains("changed by another app") == true && rig.hasRecord, "the next sync pauses")

        let same = try makeRig("ff11b")
        try same.advance(incoming)
        let target = git(same.bare, "rev-parse", "refs/heads/main")
        GitRepository.beforeRefMove = { git(same.b, "update-ref", "refs/heads/main", target) }
        expect(interrupted { _ = try same.sync() }, "the update stops when the CAS fails")
        GitRepository.beforeRefMove = nil
        _ = try same.sync()
        expect(!same.hasRecord && git(same.b, "rev-parse", "HEAD") == target, "a branch already at the target clears the record")
    }

    scenario("12. A damaged record pauses and touches nothing") {
        for (kind, make) in [("garbage", { (url: URL) throws in try Data("hello\n".utf8).write(to: url) }),
                             ("folder", { (url: URL) throws in try fm.createDirectory(at: url, withIntermediateDirectories: false) }),
                             ("symlink", { (url: URL) throws in try fm.createSymbolicLink(atPath: url.path, withDestinationPath: "/etc/hosts") })] {
            let rig = try makeRig("ff12-\(kind)")
            try make(rig.record)
            try rig.write("Local.md", "edit\n")
            let head = git(rig.b, "rev-parse", "HEAD")
            expect(pauseReason { _ = try rig.sync() }?.contains("can't be read") == true, "\(kind): sync pauses")
            expect(pauseReason { try GitRepository.open(at: rig.b.path).commitAll(message: "x", author: author) } != nil, "\(kind): commit pauses")
            expect(git(rig.b, "rev-parse", "HEAD") == head && rig.file("Local.md").contents == "edit\n", "\(kind): vault untouched")
        }
    }

    scenario("13. A permanent pause is not repeated automatically") {
        let rig = try makeRig("ff13")
        try rig.advance([Rig.put("Link.md", "Note.md", mode: "120000")])
        expect(pauseReason { _ = try rig.sync() } != nil, "first sync pauses")
        let runs = GitRepository.preflightRuns
        expect(pauseReason { _ = try rig.sync(manual: false) } != nil && GitRepository.preflightRuns == runs, "automatic sync repeats the pause without work")
        expect(pauseReason { _ = try rig.sync() } != nil && GitRepository.preflightRuns == runs + 1, "a manual sync checks again")
    }

    scenario("14. Copies are counted once per note across attempts") {
        let rig = try makeRig("ff14")
        try rig.advance([Rig.put("Note.md", "remote 1\n")])
        try rig.write("Note.md", "local\n")
        var raced = false
        GitRepository.beforeRefMove = {
            guard !raced else { return }
            raced = true
            try rig.advance([Rig.put("Note.md", "remote 2\n")])
        }
        defer { GitRepository.beforeRefMove = nil }
        let report = try rig.sync()
        expect(report.conflicts.count == 2 && report.keptBoth == ["Note.md"], "two merges, one distinct note")
        expect(report.notice == "1 note was edited on two devices. Both versions were kept.", "the notice says 1")
        expect(rig.listing.filter { $0.contains("(conflict") }.count == 2, "both incoming versions were kept as copies")
    }

    scenario("15. First sync into an empty vault fast-forwards from nothing") {
        let rig = try makeRig("ff15", clone: false)
        _ = try rig.sync()
        expect(rig.file("Note.md").contents == "base\n" && git(rig.b, "rev-parse", "HEAD") == git(rig.bare, "rev-parse", "refs/heads/main") && !rig.hasRecord,
               "files written, branch created, no record left")
    }

    scenario("16. A branch already at the target still gets its files finished") {
        let rig = try interruptedRig("ff16")
        let target = git(rig.bare, "rev-parse", "refs/heads/main")
        git(rig.b, "update-ref", "refs/heads/main", target)
        try rig.write("Other.md", "local\n")
        _ = try rig.sync()
        expect(rig.file("zz/New.md").contents == "new\n" && rig.file("zz/Zed.md").contents == "zed from remote\n" && !rig.hasRecord,
               "the missing files are written before anything is committed")
        expect(git(rig.b, "diff", "--name-only", target, "HEAD") == "Other.md", "only the local edit is committed on top")
    }

    scenario("17. The edit window: a note that changes after the check stops the update") {
        let rig = try makeRig("ff17")
        try rig.advance(incoming)
        GitRepository.beforeCheckout = { try rig.write("Note.md", "mine\n") }
        defer { GitRepository.beforeCheckout = nil }
        var retry = false
        do { _ = try rig.integrate() } catch is SyncRetry { retry = true } catch {}
        expect(retry && !rig.hasRecord, "a change since the check is a retry with no record")
        expect(rig.file("Note.md").contents == "mine\n" && !fm.fileExists(atPath: rig.file("zz/New.md").path), "nothing was written")
    }

    scenario("18. Two syncs never run the same update") {
        let rig = try makeRig("ff18")
        try rig.advance(incoming)
        // Another process holds the lock file.
        let holder = Process(), output = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = ["-I", "-c", "import fcntl,sys\nf=open(sys.argv[1],'a')\nfcntl.flock(f,fcntl.LOCK_EX)\nprint('locked',flush=True)\nsys.stdin.read()",
                            rig.b.appendingPathComponent(".git/jet-sync.lock").path]
        holder.standardOutput = output
        holder.standardInput = Pipe()
        try holder.run()
        _ = output.fileHandleForReading.availableData
        var message = ""
        do { _ = try rig.sync() } catch let error as SyncRetry { message = error.reason } catch {}
        expect(message.contains("Another Jet window") && rig.file("Note.md").contents == "base\n", "a locked vault waits, nothing written")
        holder.terminate()
        holder.waitUntilExit()
        _ = try rig.sync()
        expect(rig.file("Note.md").contents == "from remote\n", "after the other process lets go, the sync runs")

        // The record is only ever published when none exists, under a name no one else uses.
        let repo = try GitRepository.open(at: rig.b.path)
        let record = GitRepository.PendingUpdate(branch: "refs/heads/main", old: nil, target: git_oid())
        try repo.writePending(record)
        var second = ""
        do { try repo.writePending(record) } catch let error as SyncRetry { second = error.reason } catch {}
        let stillThere = (try? repo.readPending()) != nil
        expect(second.contains("still being finished") && stillThere, "a second record is refused, the first stays")
        expect(((try? fm.contentsOfDirectory(atPath: rig.b.appendingPathComponent(".git").path)) ?? []).allSatisfy { !$0.hasSuffix(".tmp") },
               "no temporary files are left behind")
        try repo.clearPending()

        // Two threads in one vault.
        let vault = work.appendingPathComponent("ff18-local")
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: vault.appendingPathComponent("A.md"))
        _ = try GitRepository.create(at: vault.path)
        var errors = [String?](repeating: nil, count: 2)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            do { _ = try SyncEngine.sync(vaultPath: vault.path, credentials: nil, author: author, deviceName: "t\(index)") } catch {
                lock.withLock { errors[index] = "\(error)" }
            }
        }
        expect(errors.allSatisfy { $0 == nil } && git(vault, "ls-tree", "--name-only", "HEAD") == "A.md", "two concurrent syncs both finish \(errors)")
    }

    scenario("19. A record that can't be saved stops the update before any file is written") {
        let rig = try makeRig("ff19")
        try rig.advance(incoming)
        let repo = try GitRepository.open(at: rig.b.path)
        try repo.fetch(credentials: nil, approvedRemote: rig.remote)
        chmod(rig.b.appendingPathComponent(".git").path, 0o555)
        var retry = false
        do { _ = try repo.integrateRemote(author: author, message: "m", conflictSuffix: "c", resolver: SyncEngine.resolve) } catch is SyncRetry { retry = true } catch {}
        chmod(rig.b.appendingPathComponent(".git").path, 0o755)
        expect(retry && rig.file("Note.md").contents == "base\n" && !rig.hasRecord, "a retry, with the vault untouched")
    }

    // Retry must not bypass ignored-file protection.
    let ignoredSeed = baseSeed + [Rig.put(".gitignore", "zzSecret.md\n")]
    let ignoredUpdate = incoming + [Rig.put("zzSecret.md", "secret theirs\n")]
    for (title, text) in [("different bytes", "mine\n"), ("a start of the incoming bytes", "secret")] {
        scenario("20. A retry still pauses for an ignored file with \(title)") {
            let rig = try makeRig("ff20-\(text.count)", seed: ignoredSeed)
            try rig.advance(ignoredUpdate)
            chmod(rig.file("zz").path, 0o555)
            expect(interrupted { _ = try rig.sync() }, "the update is cut short")
            chmod(rig.file("zz").path, 0o755)
            try rig.write("zzSecret.md", text)
            expect(pauseReason { _ = try rig.sync() }?.contains("excluded from sync") == true && rig.file("zzSecret.md").contents == text,
                   "paused, the ignored file is intact")
        }
    }
    for (title, text) in [("equal to", "private theirs\n"), ("a start of", "priv")] {
        scenario("20b. A retry accepts Jet's own ignored file (\(title) the incoming bytes)") {
            let rig = try makeRig("ff20b-\(text.count)")
            try rig.advance(incoming + [Rig.put(".gitignore", "Private.md\n"), Rig.put("Private.md", "private theirs\n")])
            let target = git(rig.bare, "rev-parse", "refs/heads/main")
            chmod(rig.file("zz").path, 0o555)
            expect(interrupted { _ = try rig.sync() }, "the update is cut short")
            chmod(rig.file("zz").path, 0o755)
            try rig.write("Private.md", text)
            try rig.write("Other.md", "local\n")
            _ = try rig.sync()
            expect(rig.file("Private.md").contents == "private theirs\n" && !rig.hasRecord, "the file is finished")
            expect(git(rig.b, "diff", "--name-only", target, "HEAD") == "Other.md", "it stays tracked and is not committed as deleted")
        }
    }

    scenario("21. The branch is checked again before it moves") {
        let rig = try makeRig("ff21")
        try rig.advance(incoming)
        GitRepository.beforeRefMove = { git(rig.b, "symbolic-ref", "HEAD", "refs/heads/other") }
        defer { GitRepository.beforeRefMove = nil }
        let start = git(rig.b, "rev-parse", "refs/heads/main")
        expect(interrupted { _ = try rig.sync() } && git(rig.b, "rev-parse", "refs/heads/main") == start, "the moved HEAD stops the update")
        expect(pauseReason { _ = try rig.sync() }?.contains("branch was changed") == true, "the next sync pauses")

        let repo = try GitRepository.open(at: rig.b.path)
        expect((try? repo.remoteTrackingRef(for: "refs/heads/feature/x")) == "refs/remotes/origin/feature/x", "the remote branch comes from the captured branch")
        expect(pauseReason { _ = try repo.remoteTrackingRef(for: "refs/tags/x") } != nil, "a name outside refs/heads/ is refused")

        let fresh = try makeRig("ff21b", clone: false)
        let foreign = git(fresh.b, "commit-tree", git(fresh.b, "hash-object", "-t", "tree", "-w", "--stdin"), "-m", "other")
        GitRepository.beforeRefMove = { git(fresh.b, "update-ref", "refs/heads/main", foreign) }
        expect(interrupted { _ = try fresh.sync() } && git(fresh.b, "rev-parse", "refs/heads/main") == foreign,
               "a branch created meanwhile is not overwritten when none existed")
    }

    scenario("22. Records are read strictly and checked before they are saved") {
        let rig = try makeRig("ff22")
        let target = String(repeating: "a", count: 40)
        let lead = "jet-pending-update 1\nbranch refs/heads/"
        let tail = "\nold none\ntarget \(target)\n"
        let bad: [(String, [UInt8])] = [
            ("malformed text", Array(lead.utf8) + [0xFF, 0xFE] + Array(tail.utf8)),
            ("an embedded NUL", Array(lead.utf8) + [0x61, 0x00] + Array(tail.utf8)),
            ("another kind of name", Array("jet-pending-update 1\nbranch refs/tags/x\nold none\ntarget \(target)\n".utf8)),
        ]
        for (kind, bytes) in bad {
            try Data(bytes).write(to: rig.record)
            expect(pauseReason { _ = try rig.sync() }?.contains("can't be read") == true, "\(kind): the record is refused")
            try fm.removeItem(at: rig.record)
        }
        let repo = try GitRepository.open(at: rig.b.path)
        var long = GitRepository.PendingUpdate(branch: "refs/heads/main", old: nil, target: git_oid())
        long.keptBoth = [String(repeating: "n", count: 300_000)]
        expect(pauseReason { try repo.writePending(long) } != nil && !rig.hasRecord, "a record that couldn't be read back is never saved")
        long.keptBoth = ["two\nlines.md"]
        expect(pauseReason { try repo.writePending(long) } != nil && !rig.hasRecord, "a name with a line break is refused")
    }

    scenario("23. A mode-only change is applied") {
        let rig = try makeRig("ff23")
        try rig.advance([Rig.put("Note.md", "base\n", mode: "100755")])
        _ = try rig.sync()
        var info = stat()
        stat(rig.file("Note.md").path, &info)
        expect((info.st_mode & S_IXUSR) != 0 && !rig.hasRecord && rig.file("Note.md").contents == "base\n", "the file becomes executable")
    }

    scenario("23b. A mode-only change is still applied by the retry") {
        let rig = try makeRig("ff23b", seed: baseSeed + [Rig.put("zzKeep.md", "keep\n")])
        try rig.advance(incoming + [Rig.put("zzKeep.md", "keep\n", mode: "100755")])
        chmod(rig.file("zz").path, 0o555)
        expect(interrupted { _ = try rig.sync() }, "the update is cut short")
        chmod(rig.file("zz").path, 0o755)
        _ = try rig.sync()
        var info = stat()
        stat(rig.file("zzKeep.md").path, &info)
        expect((info.st_mode & S_IXUSR) != 0 && !rig.hasRecord, "the retry changes the mode")
    }

    scenario("24. A copy made before an interruption is reused") {
        let rig = try interruptedRig("ff24")
        try rig.write("Note.md", "mine\n")
        GitRepository.beforeRefMove = { throw JetError("injected") }
        expect(interrupted { _ = try rig.sync() }, "the retry is cut short after the copy is written")
        GitRepository.beforeRefMove = nil
        let report = try rig.sync()
        expect(rig.listing.filter { $0.contains("(conflict") }.count == 1, "still one copy")
        expect(report.notice == "1 note was edited on two devices. Both versions were kept.", "the notice is still given")
    }

    scenario("24b. Copies made by a merge are reported after an interruption") {
        let rig = try makeRig("ff24b")
        try rig.advance([Rig.put("Note.md", "remote\n")])
        try rig.write("Note.md", "local\n")
        GitRepository.beforeRefMove = { throw JetError("injected") }
        expect(interrupted { _ = try rig.sync() }, "the merge is cut short")
        GitRepository.beforeRefMove = nil
        let report = try rig.sync()
        expect(report.keptBoth == ["Note.md"] && report.notice == "1 note was edited on two devices. Both versions were kept.", "the notice survives")
        expect(rig.listing.filter { $0.contains("(conflict") }.count == 1, "one copy")
    }

    scenario("25. Filters seen through each version's own bytes") {
        let rig = try makeRig("ff25", seed: [Rig.put("Note.md", "$Id$ base\n")])
        try Data("*.md ident\n".utf8).write(to: rig.b.appendingPathComponent(".git/info/attributes"))
        try rig.advance([Rig.put("Note.md", "$Id$ new\n")])
        expect(pauseReason { _ = try rig.integrate() }?.contains("line-ending") == true && rig.file("Note.md").contents == "$Id$ base\n",
               "an $Id$ rule pauses")
        let hidden = try makeRig("ff25b", seed: baseSeed + [Rig.put(".gitattributes", "*.md filter=x\n")])
        try hidden.write(".gitattributes", "# nothing\n")
        try hidden.advance([Rig.put("Note.md", "x\n")])
        expect(pauseReason { _ = try hidden.integrate() }?.contains("line-ending") == true, "a local settings file can't hide committed rules")
    }

    scenario("26. A copy of a note with a very long name") {
        let long = String(repeating: "a", count: 245) + ".md"
        let rig = try makeRig("ff26", seed: baseSeed + [Rig.put(long, "base\n")])
        try rig.advance([Rig.put(long, "remote\n")])
        try rig.write(long, "local\n")
        let report = try rig.sync()
        let copies = rig.listing.filter { $0.contains("(conflict") }
        expect(report.keptBoth == [long] && copies.count == 1 && copies[0].utf8.count <= 255 && rig.file(copies[0]).contents == "remote\n",
               "the copy gets a shortened name and the incoming text")
    }

    scenario("27. A folder Jet can't look into pauses with a reason") {
        let rig = try makeRig("ff27", seed: baseSeed + [Rig.put("locked/Note.md", "base\n")])
        try rig.advance([Rig.put("locked/Note.md", "remote\n")])
        try rig.write("locked/Note.md", "local\n")
        git(rig.b, "add", "-A")
        git(rig.b, "commit", "-q", "-m", "local")
        chmod(rig.file("locked").path, 0)
        defer { chmod(rig.file("locked").path, 0o755) }
        expect(pauseReason { _ = try rig.integrate() }?.contains("can't be read") == true, "paused instead of looping")
    }

    scenario("28. An unfinished update is retried on its own, then paused after three strikes") {
        let rig = try makeRig("ff28")
        try rig.advance(incoming)
        chmod(rig.file("zz").path, 0o555)
        defer { chmod(rig.file("zz").path, 0o755) }
        let ref = VaultRef(name: "ff28", location: rig.b.path)
        defer { UserDefaults.standard.removeObject(forKey: "vault.\(ref.id.uuidString).approvedRemotes") }
        let session = VaultSession(ref: ref)
        try session.setRemote(rig.remote.fetch.value, approvedRemote: rig.remote)
        awaitMain { await session.sync(author: author, userInitiated: true) }
        expect(session.needsRetry && session.syncNotice == SyncInterrupted.notice, "the failure is marked as one to retry")
        session.pendingChanges = 5
        expect(!session.autoSyncDue(now: Date()) && session.autoSyncDue(now: Date().addingTimeInterval(25)),
               "settled edits do not bypass the retry wait")
        session.pendingChanges = 0
        expect(!session.autoSyncDue(now: Date()) && session.autoSyncDue(now: Date().addingTimeInterval(25)),
               "with no edits at all, the loop still retries after a wait")
        expect(VaultSession.retryDelay(afterFailures: 1) == 20 && VaultSession.retryDelay(afterFailures: 3) == 80 && VaultSession.retryDelay(afterFailures: 9) == 120,
               "the wait grows and is capped")


        var attempts = 1
        while !session.syncPaused && attempts < 8 {
            awaitMain { await session.sync(author: author, userInitiated: false) }
            attempts += 1
        }
        expect(attempts == 4 && session.syncPaused && !session.needsRetry, "the third failed retry pauses (sync number \(attempts))")
        expect(session.syncNotice?.contains("Sync is paused to protect your notes") == true, "the banner now says why it stopped")
        session.pendingChanges = 5
        expect(!session.autoSyncDue(now: Date().addingTimeInterval(500)) , "a pause is not retried automatically")
        let runs = GitRepository.preflightRuns
        awaitMain { await session.sync(author: author, userInitiated: false) }
        expect(GitRepository.preflightRuns == runs, "an automatic sync does no work while paused")

        chmod(rig.file("zz").path, 0o755)
        awaitMain { await session.sync(author: author, userInitiated: true) }
        expect(session.lastSync != nil && session.syncNotice == nil && !session.syncPaused && !rig.hasRecord && rig.file("zz/New.md").contents == "new\n",
               "a manual sync finishes the update and clears the banner")
    }

    scenario("29. A branch already at the target is checked again before the record is cleared") {
        for kind in ["a branch switch", "a ref that moved"] {
            let rig = try interruptedRig("ff29-\(kind.hasSuffix("switch") ? "s" : "m")")
            let target = git(rig.bare, "rev-parse", "refs/heads/main")
            git(rig.b, "update-ref", "refs/heads/main", target)
            try rig.write("Other.md", "local\n")
            GitRepository.beforeRefMove = {
                if kind.hasSuffix("switch") {
                    git(rig.b, "symbolic-ref", "HEAD", "refs/heads/other")
                } else {
                    let tree = git(rig.b, "rev-parse", "HEAD^{tree}")
                    git(rig.b, "update-ref", "refs/heads/main", git(rig.b, "commit-tree", tree, "-p", target, "-m", "other app"))
                }
            }
            defer { GitRepository.beforeRefMove = nil }
            expect(interrupted { _ = try rig.sync() } && rig.hasRecord, "\(kind): the update stops and keeps its record")
            GitRepository.beforeRefMove = nil
            expect(pauseReason { _ = try rig.sync() } != nil && rig.hasRecord, "\(kind): the next sync pauses, record kept")
            expect(git(rig.b, "rev-parse", "--verify", "-q", "refs/heads/other", status: kind.hasSuffix("switch") ? 1 : 1) == "",
                   "\(kind): nothing was committed onto a new branch")
            expect(git(rig.b, "ls-tree", "--name-only", "refs/heads/main").contains("Other.md") == false, "\(kind): the local edit was not committed")
        }
    }

    scenario("30. Any exit after the record is saved removes it, and a cleanup failure is reported") {
        let rig = try makeRig("ff30")
        try rig.advance(incoming)
        GitRepository.beforeCheckout = { chmod(rig.file("Note.md").path, 0) }
        defer { GitRepository.beforeCheckout = nil; chmod(rig.file("Note.md").path, 0o644) }
        expect(pauseReason { _ = try rig.integrate() }?.contains("can't be read") == true && !rig.hasRecord, "an unreadable file stops the update and removes the record")
        chmod(rig.file("Note.md").path, 0o644)
        expect(rig.file("Note.md").contents == "base\n" && !fm.fileExists(atPath: rig.file("zz/New.md").path), "nothing was written")

        let stuck = try makeRig("ff30b")
        try stuck.advance(incoming)
        GitRepository.beforeCheckout = {
            chmod(stuck.file("Note.md").path, 0)
            chmod(stuck.b.appendingPathComponent(".git").path, 0o555)
        }
        var message = ""
        do { _ = try stuck.integrate() } catch let error as SyncRetry { message = error.reason } catch {}
        chmod(stuck.b.appendingPathComponent(".git").path, 0o755)
        chmod(stuck.file("Note.md").path, 0o644)
        GitRepository.beforeCheckout = nil
        expect(message.contains("couldn't finish saving") && stuck.hasRecord, "a record that can't be removed is reported, and kept")
        _ = try stuck.sync()
        expect(stuck.file("Note.md").contents == "from remote\n" && !stuck.hasRecord, "the next sync finishes the update")
    }

    scenario("31. A failed ignore lookup stops the update") {
        let rig = try makeRig("ff31", seed: baseSeed + [Rig.put(".gitignore", "zzNever.md\n")])
        try rig.advance([Rig.put("Added.md", "theirs\n")])
        try rig.write("Added.md", "mine\n")
        GitRepository.failIgnoreLookup = true
        defer { GitRepository.failIgnoreLookup = false }
        var message = ""
        do { _ = try rig.integrate() } catch let error as SyncRetry { message = error.reason } catch let error as SyncPaused { message = error.reason } catch {}
        expect(message.contains("excluded from sync") && message.contains("check"), "an ignore lookup that fails is not read as not ignored (\(message))")
        expect(rig.file("Added.md").contents == "mine\n" && !rig.hasRecord, "the file is intact, no record")
    }

    scenario("32. A mode-only change with core.filemode=false is applied on the first attempt") {
        let rig = try makeRig("ff32")
        git(rig.b, "config", "core.filemode", "false")
        try rig.advance([Rig.put("Note.md", "base\n", mode: "100755")])
        let report = try rig.sync()
        expect(!rig.hasRecord && report.workingTreeChanged, "no record is left and the update was applied")
        expect(git(rig.b, "rev-parse", "HEAD") == git(rig.bare, "rev-parse", "refs/heads/main"), "the branch advanced")
        expect(git(rig.b, "ls-files", "-s", "Note.md").hasPrefix("100755"), "the index advanced")
        _ = try rig.sync()
        expect(!rig.hasRecord && git(rig.b, "status", "--porcelain").isEmpty, "a second sync is quiet")
    }

    scenario("33. Lock errors: contention is waited out, interruptions repeated, the rest pause or count as strikes") {
        defer { GitRepository.lockCall = nil; GitRepository.lockWait = nil }
        let rig = try makeRig("ff33")
        var calls = 0
        GitRepository.lockCall = { _ in calls += 1; if calls == 1 { errno = EINTR; return -1 }; if calls < 4 { errno = EWOULDBLOCK; return -1 }; return 0 }
        _ = try rig.sync()
        expect(calls >= 4, "an interrupted call and brief contention are retried within the wait (\(calls) calls)")

        GitRepository.lockCall = { _ in errno = ENOTSUP; return -1 }
        var reason = pauseReason { _ = try rig.sync() }
        expect(reason?.contains("lock") == true, "a filesystem without locks pauses with a plain reason (\(reason ?? "none"))")
        var seen = 0
        GitRepository.lockCall = { _ in seen += 1; errno = ENOTSUP; return -1 }
        expect(pauseReason { _ = try rig.sync(manual: false) } != nil && seen == 0, "an automatic sync repeats the pause without trying")
        expect(pauseReason { _ = try rig.sync() } != nil && seen == 1, "a manual sync tries again")

        GitRepository.lockCall = { _ in errno = EWOULDBLOCK; return -1 }
        GitRepository.lockWait = 0.05
        let other = try makeRig("ff33b")
        var retries = 0
        for _ in 0..<2 { do { _ = try other.sync() } catch is SyncRetry { retries += 1 } catch {} }
        reason = pauseReason { _ = try other.sync() }
        expect(retries == 2 && reason?.contains("exclusive access") == true, "three failed lock attempts in a row pause (\(reason ?? "none"))")
    }

    scenario("34. A folder that can't publish the record pauses with a plain reason") {
        let rig = try makeRig("ff34")
        try rig.advance(incoming)
        GitRepository.publishFailure = (rename: ENOTSUP, link: EPERM)
        defer { GitRepository.publishFailure = nil }
        let reason = pauseReason { _ = try rig.integrate() }
        expect(reason?.contains("can't keep Jet's progress") == true && !rig.hasRecord && rig.file("Note.md").contents == "base\n", "paused, nothing written (\(reason ?? "none") \(rig.hasRecord) \(rig.file("Note.md").contents))")
        expect(((try? fm.contentsOfDirectory(atPath: rig.b.appendingPathComponent(".git").path)) ?? []).allSatisfy { !$0.hasSuffix(".tmp") }, "no temporary file is left")
    }

    scenario("35. Copy and place lines are checked on read, and records are compared byte for byte on write") {
        let rig = try makeRig("ff35")
        let head = "jet-pending-update 1\nbranch refs/heads/main\nold none\ntarget \(String(repeating: "a", count: 40))\n"
        let bad: [(String, String)] = [
            ("an absolute path", "copy /etc/hosts\n"), ("a parent folder", "copy ../x.md\n"), ("a dot folder", "copy ./x.md\n"),
            ("an empty part", "copy a//b.md\n"), (".git", "copy .git/config\n"), ("a hidden .git", "copy .g\u{200C}it/config\n"),
            ("a duplicate", "copy a.md\ncopy a.md\n"), ("a carriage return", "copy a\rb.md\n"),
            ("a place with a bad copy path", "place a.md\nto ../b.md\n"), ("a place without its path", "place a.md\n"),
            ("a place onto itself", "place a.md\nto a.md\n"),
        ]
        for (kind, lines) in bad {
            try Data((head + lines).utf8).write(to: rig.record)
            expect(pauseReason { _ = try rig.sync() }?.contains("can't be read") == true, "\(kind): the record is refused")
            try fm.removeItem(at: rig.record)
        }
        let repo = try GitRepository.open(at: rig.b.path)
        var record = GitRepository.PendingUpdate(branch: "refs/heads/main", old: nil, target: git_oid())
        record.keptBoth = ["\u{e9}.md", "e\u{301}.md", "e\u{301}.md"]
        record.places = [GitRepository.Place(original: "\u{e9}.md", destination: "x/\u{e9} (conflict).md")]
        try repo.writePending(record)
        let back = try repo.readPending()
        expect(back?.keptBoth.map { Array($0.utf8) } == [Array("\u{e9}.md".utf8), Array("e\u{301}.md".utf8)], "NFC and NFD spellings stay two notes, a repeat is dropped")
        expect(back?.places == record.places, "a place is saved and read back")
        try repo.clearPending()
        for name in ["two\rlines.md", "/abs.md", "a/../b.md"] {
            record.keptBoth = [name]
            expect(pauseReason { try repo.writePending(record) } != nil && !rig.hasRecord, "\(name.debugDescription) is never saved")
        }
    }

    scenario("36. A copy is only ever the file reserved for it") {
        let rig = try interruptedRig("ff36")
        try rig.write("Note.md", "mine\n")
        let user = ["Note (conflict 2020-01-01 00.00).md", "Note (conflict old).md"]
        try rig.write(user[0], "from remote\n")
        try rig.write(user[1], "from remote\n")
        try rig.write(".gitignore", "Note (conflict old).md\n")
        let report = try rig.sync()
        let fresh = rig.listing.filter { $0.contains("(conflict") && !user.contains($0) }
        expect(fresh.count == 1 && rig.file(fresh[0]).contents == "from remote\n", "a new copy was written beside equal-byte files that are not it")
        expect(report.notice == "1 note was edited on two devices. Both versions were kept.", "the notice says 1")
        let tracked = git(rig.b, "ls-tree", "-r", "--name-only", "HEAD")
        expect(tracked.contains(fresh[0]) && tracked.contains(user[0]) && !tracked.contains(user[1]), "the copy is committed, an ignored file is not")
    }

    for kind in ["a link", "a pipe"] {
        scenario("37. A reserved copy path that became \(kind) is not the copy") {
            let rig = try interruptedRig("ff37-\(kind.hasSuffix("link") ? "l" : "p")")
            try rig.write("Note.md", "mine\n")
            GitRepository.beforeRefMove = { throw JetError("injected") }
            defer { GitRepository.beforeRefMove = nil }
            expect(interrupted { _ = try rig.sync() }, "the retry is cut short after the copy is written")
            GitRepository.beforeRefMove = nil
            let recordText = (try? String(contentsOf: rig.record, encoding: .utf8)) ?? ""
            expect(recordText.contains("place Note.md\nto Note (conflict"), "the record names the exact copy path")
            let copies = rig.listing.filter { $0.contains("(conflict") }
            guard copies.count == 1 else { expect(false, "one copy so far"); return }
            let outsideFile = work.appendingPathComponent("ff37-outside-\(kind.hasSuffix("link") ? "l" : "p").txt")
            try Data("from remote\n".utf8).write(to: outsideFile)
            try fm.removeItem(at: rig.file(copies[0]))
            if kind.hasSuffix("link") {
                try fm.createSymbolicLink(at: rig.file(copies[0]), withDestinationURL: outsideFile)
            } else {
                mkfifo(rig.file(copies[0]).path, 0o644)
            }
            _ = try rig.sync()
            let after = rig.listing.filter { $0.contains("(conflict") && $0 != copies[0] }
            expect(after.count == 1 && rig.file(after[0]).contents == "from remote\n", "a fresh copy was written")
            expect(outsideFile.contents == "from remote\n", "nothing was written through the link")
        }
    }

    scenario("38. A copy of a very long note name made by a retry is bounded") {
        let long = String(repeating: "a", count: 245) + ".md"
        let rig = try makeRig("ff38", seed: baseSeed + [Rig.put(long, "base\n")])
        try rig.advance(incoming + [Rig.put(long, "remote\n")])
        chmod(rig.file("zz").path, 0o555)
        expect(interrupted { _ = try rig.sync() }, "the update is cut short")
        chmod(rig.file("zz").path, 0o755)
        try rig.write(long, "mine\n")
        let report = try rig.sync()
        let copies = rig.listing.filter { $0.contains("(conflict") }
        expect(report.keptBoth == [long] && copies.count == 1 && copies[0].utf8.count <= 255 && rig.file(copies[0]).contents == "remote\n",
               "the copy gets a shortened name and the incoming text")
        expect(rig.file(long).contents == "mine\n" && !rig.hasRecord, "the edit is kept and the update finished")
    }

    scenario("39. Settings files are read only up to a size") {
        let big = "# " + String(repeating: "x", count: 1_100_000) + "\n"
        let rig = try makeRig("ff39", seed: baseSeed + [Rig.put(".gitattributes", big)])
        try rig.advance(incoming)
        expect(pauseReason { _ = try rig.integrate() }?.contains("line-ending") == true && rig.file("Note.md").contents == "base\n",
               "one oversized settings file pauses")
        let many = (0..<10).map { Rig.put("d\($0)/.gitattributes", "# " + String(repeating: "y", count: 900_000) + "\n") }
        let total = try makeRig("ff39b", seed: baseSeed + many)
        try total.advance(incoming)
        expect(pauseReason { _ = try total.integrate() }?.contains("line-ending") == true && total.file("Note.md").contents == "base\n",
               "many large settings files pause on the total")
        let small = try makeRig("ff39c", seed: baseSeed + [Rig.put(".gitattributes", "# plain\n")])
        try small.advance(incoming)
        _ = try small.sync()
        expect(small.file("Note.md").contents == "from remote\n", "an ordinary settings file is fine")
    }

    scenario("40. A copy path the person excluded and edited after a cut-short retry is never pushed") {
        let rig = try interruptedRig("ff40")
        try rig.write("Note.md", "mine\n")
        GitRepository.beforeRefMove = { throw JetError("injected") }
        expect(interrupted { _ = try rig.sync() }, "the retry is cut short after the copy is staged")
        GitRepository.beforeRefMove = nil
        let first = rig.listing.filter { $0.contains("(conflict") }
        guard first.count == 1 else { expect(false, "one copy so far"); return }
        try rig.write(".gitignore", first[0] + "\n")
        try rig.write(first[0], "SECRET\n")
        _ = try rig.sync()
        let remote = git(rig.bare, "ls-tree", "-r", "--name-only", "main")
        expect(!remote.contains(first[0]) && rig.file(first[0]).contents == "SECRET\n", "the excluded edit stays on this device only")
        expect(rig.listing.filter { $0.contains("(conflict") && $0 != first[0] }.count == 1 && !rig.hasRecord, "a fresh copy was made and the update finished")
    }

    for (variant, restoreEarly) in [("restored after the copy was staged", false), ("restored before a second cut-short retry", true)] {
        scenario("45. A staged copy path that is no longer planned is never pushed once excluded and edited (\(variant))") {
            let rig = try interruptedRig("ff45\(restoreEarly ? "b" : "a")")
            try rig.write("Note.md", "mine\n")
            GitRepository.beforeRefMove = { throw JetError("injected") }
            expect(interrupted { _ = try rig.sync() }, "the retry is cut short after the copy is staged")
            GitRepository.beforeRefMove = nil
            let first = rig.listing.filter { $0.contains("(conflict") }
            guard first.count == 1 else { expect(false, "one copy so far"); return }
            try rig.write("Note.md", "from remote\n")
            if restoreEarly {
                GitRepository.beforeRefMove = { throw JetError("injected") }
                expect(interrupted { _ = try rig.sync() }, "the second retry is cut short too")
                GitRepository.beforeRefMove = nil
            }
            try rig.write(".gitignore", first[0] + "\n")
            try rig.write(first[0], "SECRET\n")
            _ = try rig.sync()
            _ = try rig.sync()
            let remote = git(rig.bare, "ls-tree", "-r", "--name-only", "main")
            expect(!remote.contains(first[0]) && rig.file(first[0]).contents == "SECRET\n", "the excluded edit stays on this device only")
            expect(git(rig.bare, "grep", "SECRET", "main", status: 1).isEmpty, "the secret is nowhere in the remote tree")
            expect(!rig.hasRecord, "the update finished")
        }
    }

    scenario("41. A copy name that the incoming ignore rules exclude is replaced after the checkout") {
        let rig = try makeRig("ff41")
        try rig.advance([Rig.put("Note.md", "from remote\n"), Rig.put("zz/.gitignore", "Zed (conflict ????-??-?? ??.??).md\n"),
                         Rig.put("zz/Zed.md", "zed from remote\n")])
        chmod(rig.file("zz").path, 0o555)
        expect(interrupted { _ = try rig.sync() }, "the update is cut short before zz/.gitignore is written")
        chmod(rig.file("zz").path, 0o755)
        try rig.write("zz/Zed.md", "mine\n")
        let report = try rig.sync()
        let copies = rig.listing.filter { $0.hasPrefix("zz/Zed (conflict") }
        expect(copies.count == 1 && rig.file(copies[0]).contents == "zed from remote\n", "the copy sits at a name that is not excluded")
        expect(git(rig.bare, "ls-tree", "-r", "--name-only", "main").contains(copies.first ?? "<none>"), "the copy is in the pushed tree")
        expect(report.notice == "1 note was edited on two devices. Both versions were kept.", "the notice counts it once")
    }

    scenario("42. A stored copy place in another folder is never used") {
        let rig = try interruptedRig("ff42")
        try rig.write("Note.md", "mine\n")
        let outside = work.appendingPathComponent("ff42-outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: rig.file("evil"), withDestinationURL: outside)
        var text = try String(contentsOf: rig.record, encoding: .utf8)
        text += "place Note.md\nto evil/Note (conflict planted).md\n"
        try Data(text.utf8).write(to: rig.record)
        _ = try rig.sync()
        expect(((try? fm.contentsOfDirectory(atPath: outside.path)) ?? ["?"]).isEmpty, "nothing was written through the link")
        let copies = rig.listing.filter { $0.hasPrefix("Note (conflict") }
        expect(copies.count == 1 && rig.file(copies[0]).contents == "from remote\n", "the copy is beside its note")
    }

    scenario("43. An empty incoming note is not copied twice after an interruption") {
        let rig = try makeRig("ff43")
        try rig.advance([Rig.put("Note.md", ""), Rig.put("zz/New.md", "new\n")])
        chmod(rig.file("zz").path, 0o555)
        expect(interrupted { _ = try rig.sync() }, "the update is cut short")
        chmod(rig.file("zz").path, 0o755)
        try rig.write("Note.md", "mine\n")
        GitRepository.beforeRefMove = { throw JetError("injected") }
        expect(interrupted { _ = try rig.sync() }, "the retry is cut short after the copy is written")
        GitRepository.beforeRefMove = nil
        let report = try rig.sync()
        expect(rig.listing.filter { $0.contains("(conflict") }.count == 1, "one copy")
        expect(report.notice == "1 note was edited on two devices. Both versions were kept.", "the notice says 1")
    }

    scenario("44. A failed durable save of a fresh record reports a cleanup that failed") {
        let rig = try makeRig("ff44")
        try rig.advance(incoming)
        let gitFolder = rig.b.appendingPathComponent(".git").path
        var fired = false
        GitRepository.failDirectorySync = {
            if fired { return false }
            fired = true
            chmod(gitFolder, 0o555)
            return true
        }
        var message = ""
        do { _ = try rig.sync() } catch let error as SyncRetry { message = error.reason } catch {}
        GitRepository.failDirectorySync = nil
        chmod(gitFolder, 0o755)
        expect(message.contains("couldn't finish saving") && rig.hasRecord, "the record that could not be removed is reported, and kept")
        _ = try rig.sync()
        expect(rig.file("Note.md").contents == "from remote\n" && !rig.hasRecord, "the next sync finishes the update")
    }

    scenario("46. A planted case-variant stale line never unstages a tracked, ignored note") {
        let seed = baseSeed + [Rig.put(".gitignore", "Foo.md\n"), Rig.put("notes/Foo.md", "foo base\n")]
        let rig = try makeRig("ff46", seed: seed)
        try rig.advance(incoming + [Rig.put("notes/Foo.md", "foo from remote\n")])
        chmod(rig.file("zz").path, 0o555)
        expect(interrupted { _ = try rig.sync() }, "the update is cut short")
        chmod(rig.file("zz").path, 0o755)
        var text = try String(contentsOf: rig.record, encoding: .utf8)
        text += "stale notes/Foo.md\nto notes/foo.md\n"
        try Data(text.utf8).write(to: rig.record)
        _ = try rig.sync()
        expect(git(rig.bare, "show", "main:notes/Foo.md") == "foo from remote", "the tracked, ignored note stays in the pushed tree")
        expect(!rig.hasRecord, "the update finished")
    }

    scenario("47. An ignored path staged by hand is never committed and its file stays") {
        let rig = try makeRig("ff47", seed: baseSeed + [Rig.put(".gitignore", "secret.md\n")])
        try rig.write("secret.md", "SECRET\n")
        git(rig.b, "add", "-f", "secret.md")
        try rig.write("Other.md", "local\n")
        _ = try rig.sync()
        let remote = git(rig.bare, "ls-tree", "-r", "--name-only", "main")
        expect(remote.contains("Other.md") && !remote.contains("secret.md"), "the ordinary note is pushed, the ignored file is not")
        expect(rig.file("secret.md").contents == "SECRET\n", "the file stays on disk")
    }

    scenario("48. A file replacing a tracked folder is never committed when ignored, and stays on disk") {
        let rig = try makeRig("ff48", seed: baseSeed + [Rig.put("Private/old.md", "old\n")])
        try Data("Private\n".utf8).write(to: rig.b.appendingPathComponent(".git/info/exclude"))
        try fm.removeItem(at: rig.file("Private"))
        try rig.write("Private", "SECRET\n")
        git(rig.b, "add", "-f", "Private")
        try rig.write("Other.md", "local\n")
        _ = try rig.sync()
        let remote = git(rig.bare, "ls-tree", "-r", "--name-only", "main")
        expect(remote.contains("Other.md") && !remote.contains("Private"), "the ordinary note is pushed, the ignored file is not")
        expect(rig.file("Private").contents == "SECRET\n", "the file stays on disk")
    }

    scenario("49. A failed read of HEAD's tree stops the sync and unstages nothing") {
        let rig = try makeRig("ff49", seed: baseSeed + [Rig.put(".gitignore", "secret.md\n"), Rig.put("secret.md", "tracked\n")])
        try rig.write("secret.md", "edited\n")
        try rig.write("Other.md", "local\n")
        let before = git(rig.b, "rev-parse", "HEAD")
        GitRepository.failHeadTreeRead = true
        defer { GitRepository.failHeadTreeRead = false }
        var failed = false
        do { _ = try rig.sync() } catch { failed = true }
        GitRepository.failHeadTreeRead = false
        expect(failed, "the sync fails")
        expect(git(rig.b, "rev-parse", "HEAD") == before && git(rig.bare, "ls-tree", "-r", "--name-only", "main").contains("secret.md"),
               "nothing was committed and the tracked note is still in the remote")
        _ = try rig.sync()
        expect(git(rig.bare, "show", "main:secret.md") == "edited", "the next sync commits the edit to the tracked, ignored note")
    }

    scenario("50. A copy excluded after it was planned is not counted and not committed") {
        let rig = try interruptedRig("ff50")
        try rig.write("Note.md", "mine\n")
        GitRepository.beforeRefMove = {
            let exclude = rig.b.appendingPathComponent(".git/info/exclude")
            try Data("*conflict*\n".utf8).write(to: exclude)
        }
        defer { GitRepository.beforeRefMove = nil }
        let report = try rig.sync()
        GitRepository.beforeRefMove = nil
        expect(rig.listing.contains { $0.contains("(conflict") }, "the copy file stays on disk")
        expect(report.keptBoth.isEmpty && report.notice == nil, "the notice does not count the excluded copy")
        expect(!git(rig.bare, "ls-tree", "-r", "--name-only", "main").contains("(conflict"), "the pushed tree has no copy")
        expect(git(rig.bare, "show", "main:Note.md") == "mine", "the local edit is pushed")
    }

    func typechangePauses(_ name: String, seed: [Rig.Put], path: String, replace: (Rig) throws -> Void, survives: (Rig) -> Bool) throws {
        let rig = try makeRig(name, seed: seed + [Rig.put(".gitignore", "\(path)\n")])
        try replace(rig)
        try rig.write("Other.md", "local\n")
        let before = git(rig.b, "rev-parse", "HEAD")
        let reason = pauseReason { _ = try rig.sync() }
        expect(reason?.contains("\(path) was changed into a different kind of item") == true, "\(name): the sync pauses with a plain reason")
        expect(git(rig.b, "rev-parse", "HEAD") == before, "\(name): HEAD is unchanged")
        expect(git(rig.bare, "ls-tree", "-r", "--name-only", "main").contains(path), "\(name): the remote still has the path")
        expect(survives(rig), "\(name): the local replacement stays on disk")
    }

    scenario("51. A tracked note replaced by an ignored symlink pauses the sync and is never deleted") {
        try typechangePauses("ff51", seed: baseSeed, path: "Note.md", replace: { rig in
            try fm.removeItem(at: rig.file("Note.md"))
            try fm.createSymbolicLink(atPath: rig.file("Note.md").path, withDestinationPath: "Other.md")
        }, survives: { (try? fm.destinationOfSymbolicLink(atPath: $0.file("Note.md").path)) == "Other.md" })
    }

    scenario("52. A tracked symlink replaced by an ignored regular file pauses the sync and is never deleted") {
        try typechangePauses("ff52", seed: baseSeed + [Rig.put("Link.md", "Note.md", mode: "120000")], path: "Link.md", replace: { rig in
            try fm.removeItem(at: rig.file("Link.md"))
            try rig.write("Link.md", "regular\n")
        }, survives: { $0.file("Link.md").contents == "regular\n" })
    }

    scenario("53. A failed read of a copy's tree entry fails the sync instead of skipping the copy") {
        let rig = try interruptedRig("ff53")
        try rig.write("Note.md", "mine\n")
        GitRepository.beforeRefMove = { GitRepository.failCopyTreeRead = true }
        defer { GitRepository.beforeRefMove = nil; GitRepository.failCopyTreeRead = false }
        var failed = false
        do { _ = try rig.sync() } catch { failed = true }
        GitRepository.beforeRefMove = nil
        GitRepository.failCopyTreeRead = false
        expect(failed, "the sync reports the unreadable tree")
    }

    scenario("54. A symlink holding the copy's bytes is not counted as the copy") {
        let rig = try interruptedRig("ff54")
        try rig.write("Note.md", "mine\n")
        GitRepository.beforeRefMove = {
            for name in rig.listing where name.contains("(conflict") {
                try fm.removeItem(at: rig.file(name))
                try fm.createSymbolicLink(atPath: rig.file(name).path, withDestinationPath: "from remote\n")
            }
        }
        defer { GitRepository.beforeRefMove = nil }
        let report = try rig.sync()
        GitRepository.beforeRefMove = nil
        expect(rig.listing.contains { $0.contains("(conflict") }, "the replaced copy stays on disk")
        expect(report.keptBoth.isEmpty, "the symlink is not counted as a kept copy")
    }

    scenario("55. The periodic pull waits for a pause in writing, but never longer than 15 minutes") {
        let rig = try makeRig("ff55")
        let ref = VaultRef(name: "ff55", location: rig.b.path)
        defer { UserDefaults.standard.removeObject(forKey: "vault.\(ref.id.uuidString).approvedRemotes") }
        let session = VaultSession(ref: ref)
        try session.setRemote(rig.remote.fetch.value, approvedRemote: rig.remote)
        awaitMain { await session.sync(author: author, userInitiated: true) }
        expect(session.lastSync != nil && !session.needsRetry, "the vault syncs")
        session.pendingChanges = 0
        session.lastSync = Date().addingTimeInterval(-400)
        expect(session.autoSyncDue(now: Date()), "a stale vault pulls when nothing is being written")
        session.didWriteFile()
        session.pendingChanges = 0
        expect(!session.autoSyncDue(now: Date()), "but not while a note is being written")
        expect(session.autoSyncDue(now: Date().addingTimeInterval(11)), "and does once the writing pauses")
        session.lastSync = Date().addingTimeInterval(-1000)
        expect(session.autoSyncDue(now: Date()), "a quarter of an hour without a pull doesn't wait for a pause")
    }
}

extension URL {
    fileprivate var contents: String { (try? String(contentsOf: self, encoding: .utf8)) ?? "<missing>" }
}
