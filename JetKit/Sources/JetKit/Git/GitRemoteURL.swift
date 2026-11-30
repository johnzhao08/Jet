import Foundation

struct GitRemoteURL: Equatable, Sendable {
    let value: String
    let host: String
    let isHTTP: Bool

    init(_ value: String) throws {
        guard !value.contains("\\"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              value.lowercased().hasPrefix(scheme + "://") else {
            throw JetError("Use an HTTPS or HTTP Git remote URL with a host.")
        }
        guard components.password == nil else {
            throw JetError("Remove the password from the Git remote URL and enter the access token separately.")
        }
        components.scheme = scheme
        components.user = nil
        guard let url = components.url, let host = url.host()?.lowercased(), !host.isEmpty,
              !host.contains("%"), components.port.map({ (1...65535).contains($0) }) ?? true else {
            throw JetError("The Git remote URL needs a valid host and port.")
        }
        self.value = url.absoluteString
        self.host = host
        isHTTP = scheme == "http"
    }
}

public struct GitRemoteEndpoints: Equatable, Sendable {
    let fetch: GitRemoteURL
    let push: GitRemoteURL

    var urls: [String] { [fetch.value, push.value] }
    var usesHTTP: Bool { fetch.isHTTP || push.isHTTP }

    var description: String {
        fetch == push ? fetch.value : "Fetch from \(fetch.value)\nPush to \(push.value)"
    }

    func requireApproval(_ approved: Bool) throws {
        guard approved else {
            if usesHTTP {
                throw JetError("Confirm unencrypted HTTP sync in Sync settings before Jet sends your access token.")
            }
            throw JetError("Confirm the Git remote in Sync settings to start syncing.")
        }
    }
}
