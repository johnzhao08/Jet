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
        guard let port = UInt16(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)) else {
            if process.isRunning { process.terminate() }
            throw JetError("Could not start the loopback Git server.")
        }
        self.process = process
        self.port = port
    }

    func stop() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    func makeRemote(_ folder: URL) throws -> GitRemoteEndpoints {
        shell("init", "--bare", "--initial-branch=main", folder.path)
        shell("-C", folder.path, "config", "http.receivepack", "true")
        let url = try GitRemoteURL("http://127.0.0.1:\(port)/\(folder.lastPathComponent)")
        return GitRemoteEndpoints(fetch: url, push: url)
    }
}
