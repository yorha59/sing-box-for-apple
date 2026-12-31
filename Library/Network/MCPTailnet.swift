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
        let subnetRoutes: [String]
        let routePeers: Bool

        init(port: Int, mcp: Bool, wdaPeers: [String], subnetRoutes: [String] = [], routePeers: Bool = false) {
            self.port = port
            self.mcp = mcp
            self.wdaPeers = wdaPeers
            self.subnetRoutes = subnetRoutes
            self.routePeers = routePeers
        }

        static let disabled = Plan(port: 0, mcp: false, wdaPeers: [])
    }

    private typealias Object = [String: Any]

    // Match only traffic from the device. Traffic arriving from Tailscale still
    // terminates at the inbound allow list and final reject below.
    private static func deviceRoutes(_ plan: Plan, inbounds: [Object]) -> [Object] {
        let tunnels = inbounds.compactMap { inbound -> String? in
            guard inbound["type"] as? String == "tun", let name = inbound["tag"] as? String,
                  !name.isEmpty else { return nil }
            return name
        }
        guard !tunnels.isEmpty else { return [] }

        func route(_ destinations: [String], excludingLocal subnet: String? = nil) -> Object {
            var conditions: [Object] = [
                ["inbound": tunnels, "network": ["tcp", "udp"], "ip_cidr": destinations, "preferred_by": [tag]],
                // Preserve the subscription's DNS interception.
                ["port": 53, "invert": true],
            ]
            if let subnet {
                // Evaluate on each new flow so Wi-Fi and cellular can switch
                // without restarting the tunnel. Prefer the local LAN on overlap.
                conditions.append(["default_interface_address": [subnet], "invert": true])
            }
            return ["type": "logical", "mode": "and", "rules": conditions, "action": "route", "outbound": tag]
        }

        var result = plan.subnetRoutes.map { route([$0], excludingLocal: $0) }
        if plan.routePeers {
            // The address ranges alone are insufficient: preferred_by also
            // requires a current route to a non-self peer.
            result.append(route(["100.64.0.0/10", "fd7a:115c:a1e0::/48"]))
        }
        return result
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
        let routes = deviceRoutes(plan, inbounds: inbounds)
        // The 1.15 host fast path would skip the inbound allowlist below.
        var endpoint: Object = [
            "type": "tailscale", "tag": tag, "state_directory": tag,
            "route_local_connections": true,
        ]
        if !routes.isEmpty {
            endpoint["preserve_screen_sharing_ports"] = true
        }
        if !plan.subnetRoutes.isEmpty, !routes.isEmpty {
            endpoint["accept_routes"] = true
        }
        endpoints.append(endpoint)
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
        access.append(contentsOf: routes)
        rules.insert(contentsOf: access, at: 0)
        route["rules"] = rules
        config["route"] = route
        config["endpoints"] = endpoints
        config["outbounds"] = outbounds
        return try String(decoding: JSONSerialization.data(withJSONObject: config), as: UTF8.self)
    }
}
