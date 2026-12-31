import CryptoKit
import Foundation

/// A separate, opt-in policy for the custom iOS tunnel. Never written into the subscription.
public enum TailnetRules {
    private static let maxBytes = 4096

    struct Policy: Decodable, Sendable {
        let version: Int
        let enabled: Bool
        let mcp: Bool
        let wdaPeers: [String]

        func plan(port: Int, approved: [String]) -> MCPTailnet.Plan {
            guard enabled, (1024 ... 65535).contains(port), port != 8100 else { return .disabled }
            return .init(port: port, mcp: mcp, wdaPeers: wdaPeers.filter(approved.contains))
        }
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func request(for url: String) throws -> URLRequest {
        // Never send a credential to a host named in a response or a redirect.
        guard var parts = URLComponents(string: url), parts.scheme == "https",
              let host = parts.host, !host.isEmpty,
              host.range(of: #"^[a-zA-Z0-9.-]+\z"#, options: .regularExpression) != nil,
              url == "https://" + host + parts.percentEncodedPath,
              parts.percentEncodedPath.range(of: #"^/[a-zA-Z0-9_-]+/singbox\z"#, options: .regularExpression) != nil
        else { throw URLError(.unsupportedURL) }
        let path = parts.percentEncodedPath
        parts.path = "/ladder-rules/ios-tailnet-v1.json"
        guard let endpoint = parts.url else { throw URLError(.unsupportedURL) }
        let token = digest("ladder-ios-tailnet-v1\n" + path)
        var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 9)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return req
    }

    static func decode(_ data: Data) throws -> Policy {
        guard data.count <= maxBytes,
              let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys) == ["version", "enabled", "mcp", "wdaPeers"]
        else { throw URLError(.cannotParseResponse) }
        let policy = try JSONDecoder().decode(Policy.self, from: data)
        guard policy.version == 1, MCPTailnet.validPeers(policy.wdaPeers) else {
            throw URLError(.cannotParseResponse)
        }
        return policy
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                        newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func fetch(_ url: String) async throws -> Policy {
        let request = try request(for: url)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 10
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == request.url, http.mimeType == "application/json",
              http.expectedContentLength <= maxBytes
        else { throw URLError(.badServerResponse) }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
            body.append(byte)
        }
        return try decode(body)
    }

    #if os(iOS)
        private static let consent = SharedPreferences.Preference<String>("mcp_tailnet_consent", defaultValue: "")

        private struct Grant: Codable {
            let profileID: Int64
            let source: String
            let mcp: Bool
            let peers: [String]
        }

        public struct Preview: Sendable {
            public let name: String
            public let enabled: Bool
            public let mcp: Bool
            public let wdaPeers: [String]
            fileprivate let profileID: Int64
            fileprivate let source: String
        }

        private static func source(_ id: Int64) async throws -> (name: String, url: String, fingerprint: String) {
            guard let profile = try await ProfileManager.get(id), profile.type == .remote,
                  let url = profile.remoteURL else { throw URLError(.unsupportedURL) }
            return (profile.name, url, digest("profile\n" + url))
        }

        public static func preview() async throws -> Preview {
            let id = try await SharedPreferences.selectedProfileID.readValue()
            let current = try await source(id)
            let rules = try await fetch(current.url)
            return Preview(name: current.name, enabled: rules.enabled, mcp: rules.mcp, wdaPeers: rules.wdaPeers,
                           profileID: id, source: current.fingerprint)
        }

        public static func enable(_ preview: Preview, port: Int) async throws {
            guard preview.enabled, (1024 ... 65535).contains(port), port != 8100,
                  try await SharedPreferences.selectedProfileID.readValue() == preview.profileID,
                  try await source(preview.profileID).fingerprint == preview.source
            else { throw URLError(.unsupportedURL) }
            let grant = Grant(profileID: preview.profileID, source: preview.source, mcp: preview.mcp, peers: preview.wdaPeers)
            let previous = try await consent.readValue()
            try await consent.writeValue(String(decoding: JSONEncoder().encode(grant), as: UTF8.self))
            do {
                try await SharedPreferences.mcpTailnetPort.writeValue(port)
            } catch {
                try? await consent.writeValue(previous)
                throw error
            }
        }

        public static func disable() async throws {
            try await SharedPreferences.batchDelete([SharedPreferences.mcpTailnetPort.name, consent.name])
        }

        static func hasGrant() async -> Bool {
            await !consent.get().isEmpty
        }

        public static func summary() async -> String? {
            let stored = await consent.get()
            guard !stored.isEmpty else { return nil }
            guard let grant = try? JSONDecoder().decode(Grant.self, from: Data(stored.utf8)),
                  await SharedPreferences.selectedProfileID.get() == grant.profileID,
                  let current = try? await source(grant.profileID), current.fingerprint == grant.source
            else { return "授权与当前订阅不符，请重新确认远程规则。" }
            let peers = grant.peers.isEmpty ? "未授权 WDA" : "WDA 授权范围 " + grant.peers.joined(separator: "、")
            return "已授权当前订阅的远程规则 · " + peers
        }

        static func resolve(_ profileID: Int64?) async -> MCPTailnet.Plan {
            do {
                let port = try await SharedPreferences.mcpTailnetPort.readValue()
                guard port != 0 else { return .disabled }
                let stored = try await consent.readValue()
                // Existing manual opt-in never grants WDA or makes a network request.
                if stored.isEmpty { return .init(port: port, mcp: true, wdaPeers: []) }
                let grant = try JSONDecoder().decode(Grant.self, from: Data(stored.utf8))
                guard grant.profileID == profileID else { return .disabled }
                let current = try await source(grant.profileID)
                guard current.fingerprint == grant.source else { return .disabled }
                let rules = try await fetch(current.url)
                guard try await consent.readValue() == stored,
                      try await SharedPreferences.mcpTailnetPort.readValue() == port,
                      try await source(grant.profileID).fingerprint == grant.source
                else { return .disabled }
                let result = rules.plan(port: port, approved: grant.peers)
                return .init(port: result.port, mcp: result.mcp && grant.mcp, wdaPeers: result.wdaPeers)
            } catch {
                // Invalid, unavailable or revoked policy never falls back to the manual MCP allow rule.
                return .disabled
            }
        }
    #endif
}
