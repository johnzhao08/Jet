import Foundation
@testable import JetKit

struct GitHTTPFixture {
    private let process: Process
    private let port: UInt16

    init(root: URL) throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Support/git-http-fixture.py").standardizedFileURL
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, root.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let ports = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).compactMap { UInt16($0) }
        guard ports.count == 2 else {
            if process.isRunning { process.terminate() }
            throw JetError("Could not start the loopback Git server.")
        }
        self.process = process
        self.port = ports[0]
    }

    func stop() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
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

    static let credentials = GitCredentials(username: "jet", password: "secret")

    struct Request: Decodable {
        let server: String
        let method: String
        let path: String
        let auth: Bool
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
