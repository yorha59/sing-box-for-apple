import Foundation

/// Applied to the in-memory iOS tunnel configuration only. The endpoint owns its
/// state and rules, so a subscription's existing tailnet keeps its own policy.
public enum MCPTailnet {
    public static let tag = "ios-mcp-tailnet"
    private static let local = "ios-mcp-loopback"

    static func applying(to content: String, port: Int, wdaPeer: String? = nil) throws -> String {
        try applying(to: content, plan: Plan(port: port, mcp: true, wdaPeers: wdaPeer.map { [$0] } ?? []))
    }

    struct Plan: Equatable, Sendable {
        let port: Int
        let mcp: Bool
        let wdaPeers: [String]

        static let disabled = Plan(port: 0, mcp: false, wdaPeers: [])
    }

    static func validPeers(_ peers: [String]) -> Bool {
        peers.count <= 8 && Set(peers).count == peers.count && peers.allSatisfy { peer in
            let octets = peer.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
            return octets.count == 4 && octets.map(String.init).joined(separator: ".") == peer
                && octets[0] == 100 && (64 ... 127).contains(octets[1])
        }
    }

    static func applying(to content: String, plan: Plan) throws -> String {
        let port = plan.port
        guard port != 0 else { return content }
        guard port != 8100, validPeers(plan.wdaPeers) else {
            throw NSError(domain: "MCPTailnet", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Expected individual Tailscale IPv4 peers and a separate MCP port",
            ])
        }
        typealias Object = [String: Any]
        guard (1024...65535).contains(port),
              var config = try JSONSerialization.jsonObject(with: Data(content.utf8), options: .json5Allowed) as? Object,
              var endpoints = (config["endpoints"] ?? [Object]()) as? [Object],
              var outbounds = (config["outbounds"] ?? [Object]()) as? [Object],
              var route = (config["route"] ?? Object()) as? Object,
              var rules = (route["rules"] ?? [Object]()) as? [Object]
        else {
            throw NSError(domain: "MCPTailnet", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid MCP tunnel configuration"])
        }
        let inbounds = config["inbounds"] as? [Object] ?? []
        guard !(inbounds + endpoints + outbounds).contains(where: {
            let name = $0["tag"] as? String
            return name == tag || name == local || $0["state_directory"] as? String == tag
        }) else {
            throw NSError(domain: "MCPTailnet", code: 2, userInfo: [NSLocalizedDescriptionKey: "MCP Tailscale tag or state directory already in use"])
        }
        endpoints.append(["type": "tailscale", "tag": tag, "state_directory": tag])
        outbounds.append(["type": "direct", "tag": local])
        // Endpoint.NewConnectionEx translates the node's own IPs to loopback.
        // Never let other incoming flows fall through to subscription rules.
        var access: [Object] = []
        if plan.mcp {
            access.append(["inbound": tag, "network": "tcp", "ip_cidr": ["127.0.0.1/32", "::1/128"],
                           "port": port, "action": "route", "outbound": local])
        }
        // WDA has no authentication. Never generate an allow rule with an empty source list.
        if !plan.wdaPeers.isEmpty {
            access.append(["inbound": tag, "network": "tcp", "source_ip_cidr": plan.wdaPeers.map { $0 + "/32" },
                           "ip_cidr": ["127.0.0.1/32"], "port": 8100, "action": "route", "outbound": local])
        }
        access.append(["inbound": tag, "action": "reject"])
        rules.insert(contentsOf: access, at: 0)
        route["rules"] = rules
        config["route"] = route
        config["endpoints"] = endpoints
        config["outbounds"] = outbounds
        return try String(decoding: JSONSerialization.data(withJSONObject: config), as: UTF8.self)
    }
}
