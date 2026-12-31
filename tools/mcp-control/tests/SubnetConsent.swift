import Foundation

/// Offline checks for the versioned policy and the exact scope granted by the user.
@main
struct SubnetConsentTest {
    static let peer = "100.64.0.1"
    static let subnet = "192.168.42.0/24"
    static let other = "10.10.0.0/16"
    static let policy: [String: Any] = [
        "version": 2, "enabled": true, "mcp": true, "wdaPeers": [peer],
        "subnetRoutes": [subnet, other], "routePeers": true,
    ]

    static func decode(_ fields: [String: Any]) throws -> TailnetRules.Policy {
        try TailnetRules.decode(JSONSerialization.data(withJSONObject: fields), version: .v2)
    }

    static func checkWireFormat() throws {
        let url = "https://subscription.example.org/example_token/singbox"
        let request = try TailnetRules.request(for: url, version: .v2)
        precondition(request.url?.absoluteString == "https://subscription.example.org/ladder-rules/ios-tailnet-v2.json")
        let token = "a25c612cfa8338d45f7c357246c1464e7969ff85d59d49f821f9395497278963"
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        let body = try JSONSerialization.data(withJSONObject: policy)
        precondition((try? TailnetRules.decode(body)) == nil)
        for (key, invalid) in [
            ("routePeers", NSNull()), ("routePeers", 1), ("routePeers", "true"), ("version", 1),
            ("subnetRoutes", NSNull()), ("subnetRoutes", [0]), ("subnetRoutes", subnet),
            ("wdaPeers", ["10.0.0.1"]), ("outbounds", []),
        ] as [(String, Any)] {
            var malformed = policy
            malformed[key] = invalid
            precondition((try? decode(malformed)) == nil)
        }
        for key in policy.keys {
            var missing = policy
            missing.removeValue(forKey: key)
            precondition((try? decode(missing)) == nil)
        }
    }

    static func checkNetworks() throws {
        let eight = (0 ..< 8).map { "192.168.0.\($0)/32" }
        for valid in [[], eight, ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"],
                      ["172.16.0.0/31", "172.16.0.2/31", "172.31.255.255/32"]] {
            var fields = policy
            fields["subnetRoutes"] = valid
            _ = try decode(fields)
        }
        let malformed = [
            "", "::/0", "0.0.0.0/0", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
            "172.0.0.0/8", "172.16.0.0/11", "172.32.0.0/16", "192.168.0.0/15", "192.169.0.0/16",
            "10.0.0.0/7", "10.0.0.0/33", "10.0.0.0/08", "10.0.0.0/+8", "10.0.1.1/24", "10.0.0/8",
            "10.0.0.256/32", "010.0.0.0/8", "10.0.0.0/8 ", "10.0.0.0/8\n", "10.0.0.0", "10.0.0.0//8",
        ]
        for routes in malformed.map({ [$0] }) + [eight + [other], [subnet, subnet],
                                                 [subnet, "192.168.0.0/16"], ["192.168.0.0/16", subnet]] {
            var fields = policy
            fields["subnetRoutes"] = routes
            precondition((try? decode(fields)) == nil, "Accepted invalid subnets \(routes)")
        }
    }

    static func checkGrant() throws {
        let legacy = #"{"profileID":1,"source":"example","mcp":true,"peers":["100.64.0.1"]}"#
        let old = try JSONDecoder().decode(TailnetRules.Grant.self, from: Data(legacy.utf8))
        precondition(old.version == .v1 && old.subnetRoutes == nil && old.routePeers == nil)
        let grant = TailnetRules.Grant(profileID: 1, source: "example", mcp: true, peers: [],
                                      subnetRoutes: [], routePeers: false)
        let saved = try JSONDecoder().decode(TailnetRules.Grant.self, from: JSONEncoder().encode(grant))
        precondition(saved.version == .v2 && saved.subnetRoutes == [] && saved.routePeers == false)
        let rules = try decode(policy)
        let unchanged = rules.plan(port: 18101, approved: old.peers)
        precondition(unchanged.subnetRoutes.isEmpty && !unchanged.routePeers && unchanged.wdaPeers == [peer])
        let limited = rules.plan(port: 18101, approved: [], approvedSubnets: [subnet, "10.0.0.0/8"],
                                 approvedMCP: false, approvedRoutePeers: true)
        precondition(limited.subnetRoutes == [subnet] && limited.routePeers && !limited.mcp && limited.wdaPeers.isEmpty)
        var update = policy
        update["routePeers"] = false
        update["subnetRoutes"] = [other]
        let revoked = try decode(update).plan(port: 18101, approved: [], approvedSubnets: [subnet], approvedRoutePeers: true)
        precondition(revoked.subnetRoutes.isEmpty && !revoked.routePeers)
        update["enabled"] = false
        let off = try decode(update).plan(port: 18101, approved: [peer], approvedSubnets: [other], approvedRoutePeers: true)
        precondition(off == .disabled)
    }

    static func main() throws {
        try checkWireFormat()
        try checkNetworks()
        try checkGrant()
    }
}
