import Foundation
@testable import JetKit

/// HTTPS redirect behaviour, the production path: Jet follows the initial redirect (GIT_REMOTE_REDIRECT_INITIAL)
/// and its own certificate callback refuses a connection to another host. The fixture's self-signed certificate is
/// trusted through the DEBUG-only `TestTrust` seam, by exact SHA-256 fingerprint.
func checkGitHTTPSRedirects(work: URL, fixture: GitHTTPFixture, author: GitAuthor) {
    print("Git HTTPS redirects and credentials")
    #if DEBUG
    TestTrust.trustedCertificateSHA256 = [fixture.certificateSHA256]
    defer { TestTrust.trustedCertificateSHA256 = [] }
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
            try Data("https redirect\n".utf8).write(to: dir.appendingPathComponent("Note.md"))
            try repo.commitAll(message: "Seed", author: author)
        }
        return repo
    }
    /// Requests the HTTPS servers saw since `mark`, as (server, path, auth).
    func seen(since mark: Int) throws -> [GitHTTPFixture.Request] {
        try fixture.requests().dropFirst(mark).filter { $0.scheme == "https" }
    }
    let refusal = "redirected to a different host"

    do {
        let bare = work.appendingPathComponent("private-https.git")
        _ = try fixture.makeRemote(bare)
        let direct = try fixture.httpsRemote("private-https.git")
        let seed = try seededClient("https-seed", direct, commit: true)
        try seed.push(credentials: creds, approvedRemote: direct)
        let tip = head(bare)
        expect(!tip.isEmpty, "HTTPS push with the pinned test certificate succeeds")

        let untrusted = try seededClient("https-untrusted", direct, commit: false)
        TestTrust.trustedCertificateSHA256 = []
        func isTrustFailure(_ error: Error) -> Bool {
            // libgit2's GIT_ECERTIFICATE message when the certificate callback declines to trust the peer.
            error.localizedDescription.contains("untrusted connection")
        }
        do {
            try untrusted.fetch(credentials: creds, approvedRemote: direct)
            expect(false, "HTTPS fetch refuses a self-signed certificate that is not pinned")
        } catch {
            expect(isTrustFailure(error),
                   "HTTPS fetch refuses a self-signed certificate that is not pinned with a trust error (\(error.localizedDescription))")
        }
        var wrongPin = Array(fixture.certificateSHA256)
        // Flip exactly the lowest bit of the first digest byte (the low hex nibble XOR 1).
        let nibble = Int(String(wrongPin[1]), radix: 16)! ^ 1
        wrongPin[1] = Character(String(nibble, radix: 16))
        TestTrust.trustedCertificateSHA256 = [String(wrongPin)]
        do {
            try untrusted.fetch(credentials: creds, approvedRemote: direct)
            expect(false, "HTTPS fetch refuses a certificate whose fingerprint differs from the pin")
        } catch {
            expect(isTrustFailure(error),
                   "HTTPS fetch refuses a certificate whose fingerprint differs from the pin with a trust error (\(error.localizedDescription))")
        }
        TestTrust.trustedCertificateSHA256 = [fixture.certificateSHA256]

        let renamed = try fixture.httpsRemote("private-https.git", prefix: "old/")
        let fetchClient = try seededClient("https-fetch", renamed, commit: false)
        var mark = try fixture.requests().count
        do {
            try fetchClient.fetch(credentials: creds, approvedRemote: renamed)
            let ref = work.appendingPathComponent("https-fetch/.git/refs/remotes/origin/main")
            let fetched = (try? String(contentsOf: ref, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            expect(fetched == tip, "HTTPS fetch follows a same-host rename redirect with credentials")
        } catch {
            expect(false, "HTTPS fetch follows a same-host rename redirect with credentials (\(error.localizedDescription))")
        }
        var requests = try seen(since: mark)
        expect(requests.contains { $0.path.hasPrefix("/old/") }, "HTTPS fetch reached the renaming /old/ endpoint")
        expect(requests.contains { $0.server == "numeric" && !$0.path.hasPrefix("/old/") && $0.auth },
               "HTTPS renamed repository received the Authorization header")

        let renamedPushBare = work.appendingPathComponent("private-https-rename-push.git")
        _ = try fixture.makeRemote(renamedPushBare)
        let renamedPush = try fixture.httpsRemote("private-https-rename-push.git", prefix: "old/")
        let pushClient = try seededClient("https-push", renamedPush, commit: true)
        do {
            try pushClient.push(credentials: creds, approvedRemote: renamedPush)
            expect(!head(renamedPushBare).isEmpty, "HTTPS push follows a same-host rename redirect with credentials")
        } catch {
            expect(false, "HTTPS push follows a same-host rename redirect with credentials (\(error.localizedDescription))")
        }

        let away = try fixture.httpsRemote("private-https.git", prefix: "away/")
        let awayFetch = try seededClient("https-away-fetch", away, commit: false)
        mark = try fixture.requests().count
        do {
            try awayFetch.fetch(credentials: creds, approvedRemote: away)
            expect(false, "HTTPS fetch refuses a cross-host redirect")
        } catch {
            expect(error.localizedDescription.contains(refusal),
                   "HTTPS fetch refuses a cross-host redirect with Jet's host-mismatch error (\(error.localizedDescription))")
        }
        requests = try seen(since: mark)
        expect(requests.contains { $0.server == "numeric" && $0.path.hasPrefix("/away/") },
               "cross-host HTTPS fetch reached the redirecting /away/ endpoint")
        expect(requests.filter { $0.server == "localhost" }.isEmpty,
               "cross-host HTTPS fetch sent no request to the other host")
        expect(requests.filter { $0.server == "localhost" && $0.auth }.isEmpty,
               "cross-host HTTPS fetch never sends Authorization to the other host")

        let awayBare = work.appendingPathComponent("private-https-away-push.git")
        _ = try fixture.makeRemote(awayBare)
        let awayPushRemote = try fixture.httpsRemote("private-https-away-push.git", prefix: "away/")
        let awayPush = try seededClient("https-away-push", awayPushRemote, commit: true)
        mark = try fixture.requests().count
        do {
            try awayPush.push(credentials: creds, approvedRemote: awayPushRemote)
            expect(false, "HTTPS push refuses a cross-host redirect")
        } catch {
            expect(error.localizedDescription.contains(refusal),
                   "HTTPS push refuses a cross-host redirect with Jet's host-mismatch error (\(error.localizedDescription))")
        }
        requests = try seen(since: mark)
        expect(requests.contains { $0.server == "numeric" && $0.path.hasPrefix("/away/") },
               "cross-host HTTPS push reached the redirecting /away/ endpoint")
        expect(requests.filter { $0.server == "localhost" }.isEmpty,
               "cross-host HTTPS push sent no request to the other host")
        expect(requests.filter { $0.server == "localhost" && $0.auth }.isEmpty,
               "cross-host HTTPS push never sends Authorization to the other host")
        expect(head(awayBare).isEmpty, "cross-host HTTPS push writes nothing")
    } catch {
        expect(false, "Git HTTPS redirect checks threw: \(error.localizedDescription)")
    }
    #else
    print("  skipped: the certificate trust seam exists only in DEBUG builds")
    #endif
}
