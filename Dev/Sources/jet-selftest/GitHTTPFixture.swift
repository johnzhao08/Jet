import CryptoKit
import Foundation
@testable import JetKit

struct GitHTTPFixture {
    private let process: Process
    private let port: UInt16
    private let tlsPort: UInt16
    private let certificateFolder: URL
    /// SHA-256 (lowercase hex) of the throwaway self-signed certificate the TLS servers present.
    let certificateSHA256: String

    init(root: URL) throws {
        let certificateFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("jet-selftest-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: certificateFolder, withIntermediateDirectories: true)
        let certificate = certificateFolder.appendingPathComponent("cert.pem")
        let key = certificateFolder.appendingPathComponent("key.pem")
        let der = certificateFolder.appendingPathComponent("cert.der")
        for arguments in [
            ["req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "2",
             "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost",
             "-keyout", key.path, "-out", certificate.path],
            ["x509", "-in", certificate.path, "-outform", "DER", "-out", der.path],
        ] {
            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            openssl.arguments = arguments
            openssl.standardError = FileHandle.nullDevice
            try openssl.run()
            openssl.waitUntilExit()
            guard openssl.terminationStatus == 0 else { throw JetError("Could not create the test TLS certificate.") }
        }
        self.certificateFolder = certificateFolder
        certificateSHA256 = SHA256.hash(data: try Data(contentsOf: der)).map { String(format: "%02x", $0) }.joined()

        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Support/git-http-fixture.py").standardizedFileURL
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, root.path, certificate.path, key.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let ports = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).compactMap { UInt16($0) }
        guard ports.count == 4 else {
            if process.isRunning { process.terminate() }
            throw JetError("Could not start the loopback Git server.")
        }
        self.process = process
        self.port = ports[0]
        self.tlsPort = ports[2]
    }

    func stop() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: certificateFolder)
    }

    func makeRemote(_ folder: URL) throws -> GitRemoteEndpoints {
        // Through the checked helper, so a failure to create the remote fails the run instead of passing quietly.
        git(folder.deletingLastPathComponent(), "init", "-q", "--bare", "--initial-branch=main", folder.path)
        git(folder, "config", "http.receivepack", "true")
        let url = try GitRemoteURL("http://127.0.0.1:\(port)/\(folder.lastPathComponent)")
        return GitRemoteEndpoints(fetch: url, push: url)
    }

    /// A repository served on `127.0.0.1`. Repositories named `private-*` require Basic auth (`credentials`).
    func remote(_ name: String) throws -> GitRemoteEndpoints {
        let url = try GitRemoteURL("http://127.0.0.1:\(port)/\(name)")
        return GitRemoteEndpoints(fetch: url, push: url)
    }

    /// The same repository reached through a same-host redirect (a renamed repository).
    func renamedRemote(_ name: String) throws -> GitRemoteEndpoints {
        let url = try GitRemoteURL("http://127.0.0.1:\(port)/old/\(name)")
        return GitRemoteEndpoints(fetch: url, push: url)
    }

    /// The same repository reached through a redirect to `localhost` on another port (a different host).
    func movedAwayRemote(_ name: String) throws -> GitRemoteEndpoints {
        let url = try GitRemoteURL("http://127.0.0.1:\(port)/away/\(name)")
        return GitRemoteEndpoints(fetch: url, push: url)
    }

    /// The same repositories over TLS (self-signed; trusted only through JetKit's DEBUG-only test seam).
    /// `prefix` is "" for the repository itself, "old/" for the same-host rename, "away/" for the cross-host redirect.
    func httpsRemote(_ name: String, prefix: String = "") throws -> GitRemoteEndpoints {
        let url = try GitRemoteURL("https://127.0.0.1:\(tlsPort)/\(prefix)\(name)")
        return GitRemoteEndpoints(fetch: url, push: url)
    }

    static let credentials = GitCredentials(username: "jet", password: "secret")

    struct Request: Decodable {
        let server: String
        let method: String
        let path: String
        let auth: Bool
        let scheme: String
    }

    /// Every request the fixture's two servers saw. "numeric" is 127.0.0.1, "localhost" is the other host.
    func requests() throws -> [Request] {
        guard let url = URL(string: "http://127.0.0.1:\(port)/__log") else { throw JetError("Bad fixture log URL.") }
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw JetError("Could not read the fixture request log: \(error.localizedDescription)")
        }
        return try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
            try JSONDecoder().decode(Request.self, from: Data($0.utf8))
        }
    }
}
