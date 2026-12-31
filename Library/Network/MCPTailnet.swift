import Foundation

/// Applied to the in-memory iOS tunnel configuration only. The endpoint owns its
/// state and rules, so a subscription's existing tailnet keeps its own policy.
public enum MCPTailnet {
    public static let tag = "ios-mcp-tailnet"
    private static let local = "ios-mcp-loopback"

    static func applying(to content: String, port: Int, wdaPeer: String? = nil) throws -> String {
        guard port != 0 else { return content }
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
        var access: [Object] = [
            ["inbound": tag, "network": "tcp", "ip_cidr": ["127.0.0.1/32", "::1/128"],
             "port": port, "action": "route", "outbound": local],
        ]
        // WDA has no authentication. Only one tailnet IPv4 peer may reach it.
        if let peer = wdaPeer {
            let octets = peer.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
            guard port != 8100, octets.count == 4, octets.map(String.init).joined(separator: ".") == peer,
                  octets[0] == 100, (64 ... 127).contains(octets[1])
            else {
                throw NSError(domain: "MCPTailnet", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Expected a single Tailscale IPv4 peer and a separate MCP port",
                ])
            }
            access.append(["inbound": tag, "network": "tcp", "source_ip_cidr": [peer + "/32"],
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
