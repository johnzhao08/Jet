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
}

extension URL {
    fileprivate var contents: String { (try? String(contentsOf: self, encoding: .utf8)) ?? "<missing>" }
}
