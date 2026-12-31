import Foundation

/// Offline checks. The only output is a synthetic multi-peer profile for sing-box check.
@main
struct RemoteTailnetTest {
    typealias Object = [String: Any]
    static let original = """
    {
      "outbounds": [{"type":"direct","tag":"original"}],
      "route": {"final":"original","rules":[{"network":"udp","action":"reject"}]}
    }
    """
    static let first = "100.64.0.1"
    static let second = "100.127.255.254"
    static let third = "100.81.1.5"

    static func checkRequest() throws {
        let url = "https://subscription.example.org/example_token/singbox"
        let request = try TailnetRules.request(for: url)
        precondition(request.url?.absoluteString == "https://subscription.example.org/ladder-rules/ios-tailnet-v1.json")
        // SHA-256 of UTF-8 "ladder-ios-tailnet-v1\n/example_token/singbox".
        let expected = "e240f9568f3eefd76ef09a9953d6f9196aed5f175d32f3d4091e09236c218270"
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + expected)
        let alternate = try TailnetRules.request(for: "https://other.example.org/example_token/singbox")
        precondition(alternate.url?.host == "other.example.org")
        for invalid in [
            "http://subscription.example.org/example_token/singbox",
            "https://subscription.example.org:443/example_token/singbox",
            "https://subscription.example.org%2Fother.example.org/example_token/singbox",
            "https://example.com@subscription.example.org/example_token/singbox",
            "https://subscription.example.org:8443/example_token/singbox",
            "https://subscription.example.org//singbox",
            "https://subscription.example.org/a/b/singbox",
            "https://subscription.example.org/a%2Fb/singbox",
            "https://subscription.example.org/a%5Cb/singbox",
            "https://subscription.example.org/%2e%2e/singbox",
            "https://subscription.example.org/a\\b/singbox",
            "https://subscription.example.org/example_token/clash",
            url + "/extra", url + "?q=extra", url + "#extra",
        ] {
            precondition((try? TailnetRules.request(for: invalid)) == nil, "Unexpected subscription URL: \(invalid)")
        }
    }

    static func policy(_ peers: [String], enabled: Bool = true, mcp: Bool = true) throws -> TailnetRules.Policy {
        let input: Object = ["version": 1, "enabled": enabled, "mcp": mcp, "wdaPeers": peers]
        return try TailnetRules.decode(JSONSerialization.data(withJSONObject: input))
    }

    static func checkDecoding() throws {
        let input = #"{"version":1,"enabled":true,"mcp":true,"wdaPeers":["100.64.0.1"]}"#
        var data = Data(input.utf8)
        data.append(Data(repeating: 0x20, count: 4096 - data.count))
        let parsed = try TailnetRules.decode(data)
        precondition(parsed.enabled && parsed.mcp && parsed.wdaPeers == [first])
        data.append(0x20)
        precondition((try? TailnetRules.decode(data)) == nil)
        for malformed in [
            "{}", "[]", "{", input.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
            input.replacingOccurrences(of: #""mcp":true"#, with: #""mcp":1"#),
            input.replacingOccurrences(of: "{", with: #"{"outbounds":[],"#),
        ] {
            precondition((try? TailnetRules.decode(Data(malformed.utf8))) == nil)
        }
        let eight = (1...8).map { "100.64.0.\($0)" }
        _ = try policy(eight)
        precondition((try? policy(eight + [second])) == nil)
        for invalid in [first, "", "100.64.0.2/32", "100.64.0.0/10", "100.64.00.2", "100.64.0.256",
                        "100.64.1", "100.63.255.255", "100.128.0.0", "127.0.0.1", "::1", "100.64.0.2 "] {
            precondition((try? policy([first, invalid])) == nil, "Invalid or duplicate peer: \(invalid)")
        }
    }

    static func checkRules(_ plan: MCPTailnet.Plan, mcp: Bool, peers: [String]) throws -> String {
        precondition(plan.port == 18207 && plan.mcp == mcp)
        precondition(plan.wdaPeers.sorted() == peers.sorted())
        let result = try MCPTailnet.applying(to: original, plan: plan)
        let config = try JSONSerialization.jsonObject(with: Data(result.utf8)) as! Object
        let route = config["route"] as! Object
        precondition(route["final"] as? String == "original")
        let rules = route["rules"] as! [Object]
        precondition(rules.last as? [String: String] == ["network": "udp", "action": "reject"])
        precondition(rules[rules.count - 2] as? [String: String] == ["inbound": MCPTailnet.tag, "action": "reject"])
        let allows = rules.dropLast(2)
        precondition(allows.allSatisfy {
            $0["inbound"] as? String == MCPTailnet.tag && $0["network"] as? String == "tcp"
                && $0["action"] as? String == "route" && $0["outbound"] as? String == "ios-mcp-loopback"
        })
        let control = allows.filter { $0["port"] as? Int == plan.port }
        let wda = allows.filter { $0["port"] as? Int == 8100 }
        precondition(allows.count == control.count + wda.count && control.count == (mcp ? 1 : 0))
        precondition(control.allSatisfy { $0["ip_cidr"] as? [String] == ["127.0.0.1/32", "::1/128"] })
        precondition(wda.isEmpty == peers.isEmpty)
        let sources = wda.flatMap { rule -> [String] in
            precondition(rule["ip_cidr"] as? [String] == ["127.0.0.1/32"])
            let cidrs = rule["source_ip_cidr"] as! [String]
            precondition(!cidrs.isEmpty)
            return cidrs
        }
        precondition(sources.sorted() == peers.map { $0 + "/32" }.sorted())
        return result
    }

    static func main() throws {
        try checkRequest()
        try checkDecoding()
        let remote = try policy([first, second])
        let off = try policy([first], enabled: false)
        for plan in [remote.plan(port: 0, approved: [first]), off.plan(port: 18207, approved: [first])] {
            let content = try MCPTailnet.applying(to: original, plan: plan)
            precondition(plan.port == 0 && content == original)
        }
        let collision = remote.plan(port: 8100, approved: [first])
        precondition(collision.port == 0 || (try? MCPTailnet.applying(to: original, plan: collision)) == nil)
        _ = try checkRules(remote.plan(port: 18207, approved: []), mcp: true, peers: [])
        _ = try checkRules(remote.plan(port: 18207, approved: [third]), mcp: true, peers: [])
        _ = try checkRules(remote.plan(port: 18207, approved: [second, third]), mcp: true, peers: [second])
        let wdaOnly = try policy([first], mcp: false)
        _ = try checkRules(wdaOnly.plan(port: 18207, approved: [first, third]), mcp: false, peers: [first])
        let both = remote.plan(port: 18207, approved: [second, third, first])
        print(try checkRules(both, mcp: true, peers: [first, second]))
    }
}
